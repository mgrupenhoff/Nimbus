import FileProvider
import Testing
import Foundation
import RcloneKit
import os
@testable import Nimbus

private final class FakeDomainRclone: DomainRclone, @unchecked Sendable {
    enum Call: Equatable, Sendable {
        case listFiles(fs: String, remote: String, timeout: TimeInterval?)
        case item(fs: String, remote: String)
        case search(fs: String, query: String)
        case combineUpstreams(fs: String)
    }

    struct State: Sendable {
        var calls: [Call] = []
        var listResults: [String: Result<[FileItem], any Error>] = [:]
        var itemResults: [String: Result<FileItem?, any Error>] = [:]
        var searchResults: [String: Result<[FileItem], any Error>] = [:]
        var combineUpstreamsResults: [String: Result<[CombineUpstream]?, any Error>] = [:]
        /// `hashTypes` of every list, item and search call, by fs.
        var hashTypes: [String: [String]] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var calls: [Call] {
        state.withLock { $0.calls }
    }

    var hashTypes: [String: [String]] {
        state.withLock { $0.hashTypes }
    }

    func stubList(fs: String, remote: String, result: Result<[FileItem], any Error>) {
        state.withLock { $0.listResults["\(fs)|\(remote)"] = result }
    }

    func stubItem(fs: String, remote: String, result: Result<FileItem?, any Error>) {
        state.withLock { $0.itemResults["\(fs)|\(remote)"] = result }
    }

    func stubSearch(fs: String, result: Result<[FileItem], any Error>) {
        state.withLock { $0.searchResults[fs] = result }
    }

    func stubCombineUpstreams(fs: String, result: Result<[CombineUpstream]?, any Error>) {
        state.withLock { $0.combineUpstreamsResults[fs] = result }
    }

    func listFiles(fs: String, remote: String, recurse: Bool, filesOnly: Bool, hashTypes: [String], timeout: TimeInterval?) async throws -> [FileItem] {
        let result = state.withLock { state -> Result<[FileItem], any Error> in
            state.calls.append(.listFiles(fs: fs, remote: remote, timeout: timeout))
            state.hashTypes[fs] = hashTypes
            return state.listResults["\(fs)|\(remote)"] ?? .success([])
        }
        return try result.get()
    }

    func item(fs: String, remote: String, hashTypes: [String]) async throws -> FileItem? {
        let result = state.withLock { state -> Result<FileItem?, any Error> in
            state.calls.append(.item(fs: fs, remote: remote))
            state.hashTypes[fs] = hashTypes
            return state.itemResults["\(fs)|\(remote)"] ?? .success(nil)
        }
        return try result.get()
    }

    func search(fs: String, query: String, hashTypes: [String]) async throws -> [FileItem] {
        let result = state.withLock { state -> Result<[FileItem], any Error> in
            state.calls.append(.search(fs: fs, query: query))
            state.hashTypes[fs] = hashTypes
            return state.searchResults[fs] ?? .success([])
        }
        return try result.get()
    }

    /// As `RcloneClient` does: one hop through a combine given at its root.
    func publicLinkLocation(fs: String, remote: String) async throws -> (fs: String, remote: String) {
        guard let upstreams = try await combineUpstreams(fs: fs),
              let located = CombineUpstreams.locate(remote, in: upstreams) else {
            return (fs, remote)
        }
        return (located.upstream.target, located.remote)
    }

    func combineUpstreams(fs: String) async throws -> [CombineUpstream]? {
        let result = state.withLock { state -> Result<[CombineUpstream]?, any Error> in
            state.calls.append(.combineUpstreams(fs: fs))
            return state.combineUpstreamsResults[fs] ?? .success(nil)
        }
        return try result.get()
    }
}

private enum FakeSearchError: Error, Equatable {
    case memberDown
}

@Suite("DomainFS")
struct DomainFSTests {
    static func makeFile(
        path: String,
        name: String? = nil,
        size: Int64 = 42,
        isDir: Bool = false,
        modTime: Date? = Date(timeIntervalSince1970: 1_700_000_000),
        fileID: String? = "id-1",
        qualifiedRemotePath: String? = nil
    ) -> FileItem {
        let resolvedName = name ?? (path as NSString).lastPathComponent
        return FileItem(
            path: path,
            name: resolvedName,
            size: size,
            mimeType: isDir ? "inode/directory" : "text/plain",
            modTime: modTime,
            isDir: isDir,
            fileID: fileID,
            qualifiedRemotePath: qualifiedRemotePath ?? path
        )
    }

    @Test func listMapsMemberPathsBack() async throws {
        let fake = FakeDomainRclone()
        let mod = Date(timeIntervalSince1970: 1_700_000_123)
        fake.stubList(fs: "gdrive:Work", remote: "a", result: .success([
            Self.makeFile(path: "a/x", name: "x", size: 99, modTime: mod, fileID: "f1"),
        ]))
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["docs": "gdrive:Work"]),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)

        let items = try await fs.list("docs/a")
        #expect(fake.calls == [.listFiles(fs: "gdrive:Work", remote: "a", timeout: DomainFS.listTimeout)])
        #expect(items.count == 1)
        #expect(items[0].path == "docs/a/x")
        #expect(items[0].name == "x")
        #expect(items[0].size == 99)
        #expect(items[0].modTime == mod)
        #expect(items[0].fileID == "f1")
        #expect(items[0].qualifiedRemotePath == "work:docs/a/x")
    }

    @Test func rootListedWithoutRclone() async throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["pics": "photos:", "docs": "gdrive:Work"]
            ),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)

        let items = try await fs.list("")
        #expect(fake.calls.isEmpty)
        #expect(items.map(\.path) == ["docs", "pics"])
        #expect(items.map(\.name) == ["docs", "pics"])
        #expect(items.allSatisfy {
            $0.isDir
                && $0.size == -1
                && $0.mimeType == "inode/directory"
                && $0.modTime == DomainFS.defaultSynthesizedModTime
        })
        #expect(items.map(\.qualifiedRemotePath) == ["work:docs", "work:pics"])
    }

    @Test func topLevelItemWithoutRclone() async throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["docs": "gdrive:Work"]),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)

        let docs = try await fs.item("docs")
        #expect(docs?.path == "docs")
        #expect(docs?.name == "docs")
        #expect(docs?.isDir == true)
        #expect(docs?.qualifiedRemotePath == "work:docs")

        let nope = try await fs.item("nope")
        #expect(nope == nil)
        #expect(fake.calls.isEmpty)
    }

    @Test func topLevelWritesRefusedWithoutRclone() throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["docs": "gdrive:Work"]),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)

        #expect(throws: DomainFSRefusal.fixedTopLevel) {
            _ = try fs.location("")
        }
        #expect(throws: DomainFSRefusal.fixedTopLevel) {
            _ = try fs.location("docs")
        }
        #expect(throws: DomainFSRefusal.unknownFolder) {
            _ = try fs.location("nope/x")
        }
        #expect(try fs.refusesWrite(at: "") == true)
        #expect(try fs.refusesWrite(at: "docs") == true)
        #expect(try fs.refusesWrite(at: "docs/a") == false)
        #expect(fake.calls.isEmpty)
    }

    @Test func noEntryFallsBackToWhole() async throws {
        let fake = FakeDomainRclone()
        let raw = Self.makeFile(path: "docs", name: "docs", isDir: true, qualifiedRemotePath: "docs")
        fake.stubList(fs: "work:", remote: "", result: .success([raw]))
        let fs = DomainFS(client: fake, remoteName: "work", entries: [:])

        #expect(!fs.isRouted)
        #expect(try fs.refusesWrite(at: "docs") == nil)
        let items = try await fs.list("")
        #expect(fake.calls == [.listFiles(fs: "work:", remote: "", timeout: DomainFS.listTimeout)])
        #expect(items.count == 1)
        #expect(items[0].path == "docs")
        #expect(items[0].qualifiedRemotePath == "docs")
    }

    @Test func wholeDomainUnchanged() async throws {
        let fake = FakeDomainRclone()
        let file = Self.makeFile(path: "a/b.txt", name: "b.txt", qualifiedRemotePath: "a/b.txt")
        fake.stubList(fs: "gdrive:", remote: "a", result: .success([file]))
        fake.stubItem(fs: "gdrive:", remote: "a/b.txt", result: .success(file))
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, fixedTopLevel: false),
        ]
        let fs = DomainFS(client: fake, remoteName: "gdrive", entries: entries)

        #expect(!fs.isRouted)
        #expect(try fs.refusesWrite(at: "a") == nil)
        #expect(try fs.location("a/b.txt") == MemberLocation(fs: "gdrive:", remote: "a/b.txt", prefix: ""))
        let listed = try await fs.list("a")
        #expect(listed.map(\.path) == ["a/b.txt"])
        let stat = try await fs.item("a/b.txt")
        #expect(stat?.path == "a/b.txt")
        #expect(fake.calls == [
            .listFiles(fs: "gdrive:", remote: "a", timeout: DomainFS.listTimeout),
            .item(fs: "gdrive:", remote: "a/b.txt"),
        ])
    }

    @Test func synthesizedFolderDatesAreStableAndWholeSecond() async throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "outer": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "in": "inner:"]
            ),
            "inner": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["x": "gdrive:X"]
            ),
        ]

        // Default static timestamp is non-nil, whole-second, and stable across instances and calls.
        #expect(DomainFS.defaultSynthesizedModTime.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) == 0)
        let defaultA = DomainFS(client: fake, remoteName: "outer", entries: entries)
        let defaultB = DomainFS(client: fake, remoteName: "outer", entries: entries)
        let firstRoot = try await defaultA.list("")
        let secondRoot = try await defaultB.list("")
        #expect(firstRoot.map(\.modTime) == secondRoot.map(\.modTime))
        #expect(firstRoot.allSatisfy { $0.modTime == DomainFS.defaultSynthesizedModTime })

        // Injected timestamp (truncated to whole seconds) applies to root, top-level, and nested virtual folders.
        let expected = Date(timeIntervalSince1970: 1_700_000_500)
        let injected = Date(timeIntervalSince1970: 1_700_000_500.75)
        let fs = DomainFS(client: fake, remoteName: "outer", entries: entries, synthesizedModTime: injected)

        let rootFirst = try await fs.list("")
        let rootSecond = try await fs.list("")
        #expect(rootFirst.allSatisfy { $0.modTime == expected })
        #expect(rootSecond.map(\.modTime) == rootFirst.map(\.modTime))

        let nestedFirst = try await fs.list("in")
        let nestedSecond = try await fs.list("in")
        #expect(nestedFirst.map(\.modTime) == [expected])
        #expect(nestedSecond.map(\.modTime) == nestedFirst.map(\.modTime))

        #expect(try await fs.item("")?.modTime == expected)
        #expect(try await fs.item("docs")?.modTime == expected)
        #expect(try await fs.item("in/x")?.modTime == expected)
        #expect(fake.calls.isEmpty)
    }

    @Test func refusesCreateChecksCombineRoots() throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "outer": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "in": "inner:"]
            ),
            "inner": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["x": "gdrive:X"]
            ),
        ]
        let routed = DomainFS(client: fake, remoteName: "outer", entries: entries)
        #expect(try routed.refusesCreate(in: "") == true)
        #expect(try routed.refusesCreate(in: "docs") == false)
        #expect(try routed.refusesCreate(in: "docs/sub") == false)
        #expect(try routed.refusesCreate(in: "in") == true)
        #expect(try routed.refusesCreate(in: "in/x") == false)

        let unrouted = DomainFS(client: fake, remoteName: "outer", entries: [:])
        #expect(try unrouted.refusesCreate(in: "") == nil)
        #expect(try unrouted.refusesCreate(in: "docs") == nil)
    }

    @Test func listMemberRootNestedRootAndUnknown() async throws {
        let fake = FakeDomainRclone()
        let stamp = Date(timeIntervalSince1970: 1_700_000_900)
        fake.stubList(fs: "gdrive:Work", remote: "", result: .success([
            Self.makeFile(path: "report.pdf", name: "report.pdf"),
        ]))
        let entries: [String: CloudCapabilities.Entry] = [
            "outer": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "in": "inner:"]
            ),
            "inner": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["x": "gdrive:X", "y": "photos:"]
            ),
        ]
        let fs = DomainFS(client: fake, remoteName: "outer", entries: entries, synthesizedModTime: stamp)

        let memberRoot = try await fs.list("docs")
        #expect(fake.calls == [.listFiles(fs: "gdrive:Work", remote: "", timeout: DomainFS.listTimeout)])
        #expect(memberRoot.map(\.path) == ["docs/report.pdf"])
        #expect(memberRoot.map(\.qualifiedRemotePath) == ["outer:docs/report.pdf"])

        let nestedRoot = try await fs.list("in")
        #expect(fake.calls.count == 1)
        #expect(nestedRoot.map(\.path) == ["in/x", "in/y"])
        #expect(nestedRoot.map(\.name) == ["x", "y"])
        #expect(nestedRoot.map(\.qualifiedRemotePath) == ["outer:in/x", "outer:in/y"])
        #expect(nestedRoot.allSatisfy { $0.isDir && $0.modTime == stamp })

        await #expect(throws: DomainFSRefusal.unknownFolder) {
            _ = try await fs.list("nope")
        }
        #expect(fake.calls.count == 1)
    }

    @Test func itemMapsMemberPathAndNestedTopLevel() async throws {
        let fake = FakeDomainRclone()
        let stamp = Date(timeIntervalSince1970: 1_700_000_950)
        let mod = Date(timeIntervalSince1970: 1_700_000_200)
        fake.stubItem(fs: "gdrive:Work", remote: "a/x", result: .success(
            Self.makeFile(path: "a/x", name: "x", size: 77, modTime: mod, fileID: "id-x")
        ))
        let entries: [String: CloudCapabilities.Entry] = [
            "outer": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "in": "inner:"]
            ),
            "inner": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["x": "gdrive:X"]
            ),
        ]
        let fs = DomainFS(client: fake, remoteName: "outer", entries: entries, synthesizedModTime: stamp)

        let memberItem = try await fs.item("docs/a/x")
        #expect(memberItem?.path == "docs/a/x")
        #expect(memberItem?.name == "x")
        #expect(memberItem?.qualifiedRemotePath == "outer:docs/a/x")
        #expect(memberItem?.modTime == mod)
        #expect(fake.calls == [.item(fs: "gdrive:Work", remote: "a/x")])

        let nestedTop = try await fs.item("in/x")
        #expect(nestedTop?.name == "x")
        #expect(nestedTop?.path == "in/x")
        #expect(nestedTop?.isDir == true)
        #expect(nestedTop?.modTime == stamp)
        #expect(nestedTop?.qualifiedRemotePath == "outer:in/x")
        #expect(fake.calls.count == 1)
    }

    @Test func searchUnroutedCombineFansOutPerUpstream() async throws {
        let fake = FakeDomainRclone()
        fake.stubCombineUpstreams(fs: "work:", result: .success([
            CombineUpstream(folder: "docs", target: "gdrive:Work"),
            CombineUpstream(folder: "gone", target: "broken:"),
        ]))
        fake.stubSearch(fs: "gdrive:Work", result: .success([
            Self.makeFile(path: "sub/report.pdf", name: "report.pdf"),
        ]))
        fake.stubSearch(fs: "broken:", result: .failure(FakeSearchError.memberDown))

        let fs = DomainFS(client: fake, remoteName: "work", entries: [:])
        let failures = OSAllocatedUnfairLock(initialState: [String]())

        let results = try await fs.searchHits("report") { folder, _ in
            failures.withLock { $0.append(folder) }
        }.map(\.file)

        #expect(!fs.isRouted)
        #expect(results.map(\.path) == ["docs/sub/report.pdf"])
        #expect(results.map(\.qualifiedRemotePath) == ["work:docs/sub/report.pdf"])
        #expect(failures.withLock { $0 } == ["gone"])
        #expect(fake.calls.contains(.combineUpstreams(fs: "work:")))
        #expect(!fake.calls.contains(.search(fs: "work:", query: "report")))
    }

    @Test func searchPlainCloudRunsSingleSearch() async throws {
        let fake = FakeDomainRclone()
        fake.stubSearch(fs: "gdrive:", result: .success([
            Self.makeFile(path: "notes.txt", name: "notes.txt", qualifiedRemotePath: "gdrive:notes.txt"),
        ]))
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, fixedTopLevel: false),
        ]
        let fs = DomainFS(client: fake, remoteName: "gdrive", entries: entries)
        let failures = OSAllocatedUnfairLock(initialState: [String]())

        let results = try await fs.searchHits("notes") { folder, _ in
            failures.withLock { $0.append(folder) }
        }.map(\.file)

        #expect(results.map(\.path) == ["notes.txt"])
        #expect(failures.withLock { $0 }.isEmpty)
        #expect(fake.calls == [
            .combineUpstreams(fs: "gdrive:"),
            .search(fs: "gdrive:", query: "notes"),
        ])
    }

    @Test func searchUnroutedCombineUpstreamsErrorAndCancellation() async throws {
        let fake = FakeDomainRclone()
        fake.stubCombineUpstreams(fs: "work:", result: .failure(FakeSearchError.memberDown))
        fake.stubSearch(fs: "work:", result: .success([
            Self.makeFile(path: "fallback.txt", name: "fallback.txt", qualifiedRemotePath: "work:fallback.txt"),
        ]))
        let fs = DomainFS(client: fake, remoteName: "work", entries: [:])

        let results = try await fs.searchHits("fallback") { _, _ in }.map(\.file)
        #expect(results.map(\.path) == ["fallback.txt"])
        #expect(fake.calls == [
            .combineUpstreams(fs: "work:"),
            .search(fs: "work:", query: "fallback"),
        ])

        let cancellingFake = FakeDomainRclone()
        cancellingFake.stubCombineUpstreams(fs: "work:", result: .failure(CancellationError()))
        let cancellingFS = DomainFS(client: cancellingFake, remoteName: "work", entries: [:])
        await #expect(throws: CancellationError.self) {
            _ = try await cancellingFS.searchHits("anything") { _, _ in }
        }
        #expect(cancellingFake.calls == [.combineUpstreams(fs: "work:")])
    }

    @Test func searchFansOutPerMember() async throws {
        let fake = FakeDomainRclone()
        fake.stubSearch(fs: "gdrive:Work", result: .success([
            Self.makeFile(path: "sub/report.pdf", name: "report.pdf"),
        ]))
        fake.stubSearch(fs: "broken:", result: .failure(FakeSearchError.memberDown))
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "gone": "broken:"]
            ),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)
        let failures = OSAllocatedUnfairLock(initialState: [String]())

        let results = try await fs.searchHits("report") { folder, _ in
            failures.withLock { $0.append(folder) }
        }.map(\.file)

        #expect(results.map(\.path) == ["docs/sub/report.pdf"])
        #expect(results.map(\.qualifiedRemotePath) == ["work:docs/sub/report.pdf"])
        #expect(failures.withLock { $0 } == ["gone"])
    }

    @Test func folderMoveBetweenMembers() throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "pics": "photos:"]
            ),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)

        let src = try fs.location("docs/a")
        let dst = try fs.location("pics/b")
        #expect(src.qualified == "gdrive:Work/a")
        #expect(dst.qualified == "photos:b")

        let fileSrc = try fs.location("docs/a/note.txt")
        let fileDst = try fs.location("pics/b/note.txt")
        #expect(fileSrc == MemberLocation(fs: "gdrive:Work", remote: "a/note.txt", prefix: "docs"))
        #expect(fileDst == MemberLocation(fs: "photos:", remote: "b/note.txt", prefix: "pics"))
    }

    @Test func alreadyMovedAcrossMembers() async throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["docs": "gdrive:Work", "pics": "photos:"]
            ),
        ]
        let fs = DomainFS(client: fake, remoteName: "work", entries: entries)

        // Source gone in docs, destination exists as a directory in pics -> already moved.
        fake.stubItem(fs: "gdrive:Work", remote: "a", result: .success(nil))
        fake.stubItem(fs: "photos:", remote: "b", result: .success(
            Self.makeFile(path: "b", name: "b", size: -1, isDir: true)
        ))
        #expect(try await fs.alreadyMoved(from: "docs/a", to: "pics/b", isDirectory: true))
        #expect(fake.calls == [
            .item(fs: "gdrive:Work", remote: "a"),
            .item(fs: "photos:", remote: "b"),
        ])

        // Type mismatch (expecting a file, destination is a directory) -> not already moved.
        #expect(try await !fs.alreadyMoved(from: "docs/a", to: "pics/b", isDirectory: false))

        // Source still present -> not already moved.
        fake.stubItem(fs: "gdrive:Work", remote: "a", result: .success(
            Self.makeFile(path: "a", name: "a", size: -1, isDir: true)
        ))
        #expect(try await !fs.alreadyMoved(from: "docs/a", to: "pics/b", isDirectory: true))

        // Neither source nor destination exists -> not already moved.
        fake.stubItem(fs: "gdrive:Work", remote: "a", result: .success(nil))
        fake.stubItem(fs: "photos:", remote: "b", result: .success(nil))
        #expect(try await !fs.alreadyMoved(from: "docs/a", to: "pics/b", isDirectory: true))
    }

    // MARK: - The one location

    /// `#clouds` as `CloudCapabilities` publishes it, over a combine member `work`.
    private static let cloudsEntries: [String: CloudCapabilities.Entry] = [
        "#clouds": .init(
            shareLinks: false, fixedTopLevel: true,
            memberRemotes: ["a": "a", "work": "work"], memberTargets: ["a": "a:", "work": "work:"]
        ),
        "work": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["docs": "gdrive:Work"]),
    ]

    @Test func oneLocationRootListsMembersWithoutRclone() async throws {
        let fake = FakeDomainRclone()
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: Self.cloudsEntries)

        let items = try await fs.list("")
        #expect(items.map(\.path) == ["a", "work"])
        #expect(items.map(\.qualifiedRemotePath) == ["#clouds:a", "#clouds:work"])
        #expect(fake.calls.isEmpty)
    }

    @Test func oneLocationMemberPathsRouteToTheMember() async throws {
        let fake = FakeDomainRclone()
        fake.stubList(fs: "a:", remote: "x", result: .success([Self.makeFile(path: "x/f", name: "f")]))
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: Self.cloudsEntries)

        let items = try await fs.list("a/x")
        #expect(fake.calls == [.listFiles(fs: "a:", remote: "x", timeout: DomainFS.listTimeout)])
        #expect(items.map(\.path) == ["a/x/f"])
        #expect(items.map(\.qualifiedRemotePath) == ["#clouds:a/x/f"])
    }

    @Test func savedEmptyMembersListNothing() async throws {
        let fake = FakeDomainRclone()
        let entries: [String: CloudCapabilities.Entry] = [
            "#clouds": .init(shareLinks: false, fixedTopLevel: true, memberRemotes: [:], memberTargets: [:]),
        ]
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: entries)

        #expect(try await fs.list("").isEmpty)
        #expect(try await fs.item("") != nil)
        #expect(try await fs.searchHits("q", onMemberFailure: { _, _ in }).isEmpty)
        #expect(fake.calls.isEmpty)
    }

    @Test func aCombineMemberRoutesThroughItsOwnMembers() async throws {
        let fake = FakeDomainRclone()
        fake.stubList(fs: "gdrive:Work", remote: "f", result: .success([Self.makeFile(path: "f/g", name: "g")]))
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: Self.cloudsEntries)

        let items = try await fs.list("work/docs/f")
        #expect(fake.calls == [.listFiles(fs: "gdrive:Work", remote: "f", timeout: DomainFS.listTimeout)])
        #expect(items.map(\.path) == ["work/docs/f/g"])
        #expect(try fs.refusesWrite(at: "work/docs") == true)
        #expect(try fs.refusesWrite(at: "work/docs/f") == false)
        #expect(try fs.refusesWrite(at: "work") == true)
    }

    @Test func aLeavingMemberStaysListedAndItsFolderFails() async throws {
        let fake = FakeDomainRclone()
        fake.stubList(fs: "gone:", remote: "", result: .failure(FakeSearchError.memberDown))
        let entries: [String: CloudCapabilities.Entry] = [
            "#clouds": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["gone": "gone:"]),
        ]
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: entries)

        #expect(try await fs.list("").map(\.path) == ["gone"])
        await #expect(throws: FakeSearchError.memberDown) { _ = try await fs.list("gone") }
        #expect(try await fs.item("gone")?.isDir == true)
        #expect(try await fs.item("gone/x") == nil)
        #expect(fake.calls.contains(.item(fs: "gone:", remote: "x")))
    }

    @Test func refusesMoveChecksSourceDestinationAndItsParent() throws {
        let fs = DomainFS(client: FakeDomainRclone(), remoteName: "#clouds", entries: Self.cloudsEntries)

        #expect(try fs.refusesMove(from: "a/x", to: "a/y", inParent: "a") == false)
        #expect(try fs.refusesMove(from: "a", to: "b", inParent: "") == true)
        #expect(try fs.refusesMove(from: "a/x", to: "x", inParent: "") == true)
        #expect(try fs.refusesMove(from: "a/x", to: "work/x", inParent: "work") == true)
        #expect(try fs.refusesMove(from: "a/x", to: "work/docs/x", inParent: "work/docs") == false)
        let plain = DomainFS(client: FakeDomainRclone(), remoteName: "gdrive", entries: [:])
        #expect(try plain.refusesMove(from: "a", to: "b", inParent: "") == nil)
        let missing = DomainFS(client: FakeDomainRclone(), remoteName: "#clouds", entries: [:])
        #expect(throws: DomainFSRefusal.membersUnavailable) {
            _ = try missing.refusesMove(from: "a", to: "b", inParent: "")
        }
    }

    @Test func withoutMembersEveryEntryPointRefuses() async {
        let fake = FakeDomainRclone()
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: [:])

        await #expect(throws: DomainFSRefusal.membersUnavailable) { _ = try await fs.list("") }
        await #expect(throws: DomainFSRefusal.membersUnavailable) { _ = try await fs.item("a") }
        await #expect(throws: DomainFSRefusal.membersUnavailable) {
            _ = try await fs.searchHits("q", onMemberFailure: { _, _ in })
        }
        await #expect(throws: DomainFSRefusal.membersUnavailable) {
            _ = try await fs.alreadyMoved(from: "a", to: "b", isDirectory: false)
        }
        #expect(throws: DomainFSRefusal.membersUnavailable) { _ = try fs.location("a/x") }
        #expect(throws: DomainFSRefusal.membersUnavailable) { _ = try fs.refusesWrite(at: "a") }
        #expect(throws: DomainFSRefusal.membersUnavailable) { _ = try fs.refusesCreate(in: "") }
        await #expect(throws: DomainFSRefusal.membersUnavailable) { _ = try await fs.shareLinkLocation("a/x") }
        #expect(fake.calls.isEmpty)
    }

    @Test func aPlainCloudWithNoEntriesStillRoutesWhole() async throws {
        let fake = FakeDomainRclone()
        let fs = DomainFS(client: fake, remoteName: "gdrive", entries: [:])

        #expect(try fs.location("a/b") == MemberLocation(fs: "gdrive:", remote: "a/b", prefix: ""))
        _ = try await fs.list("a")
        #expect(fake.calls == [.listFiles(fs: "gdrive:", remote: "a", timeout: DomainFS.listTimeout)])
    }

    // MARK: - Share link location

    @Test func shareLinkLocationOfAPlainCloudIsItsOwn() async throws {
        let fs = DomainFS(client: FakeDomainRclone(), remoteName: "gdrive", entries: [:])
        let target = try await fs.shareLinkLocation("a/b.pdf")
        #expect(target == ("gdrive:", "a/b.pdf"))
    }

    @Test func shareLinkLocationFollowsRoutedNestedCombines() async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "outer": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["in": "inner:"]),
            "inner": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["g": "gdrive:Work"]),
        ]
        let fake = FakeDomainRclone()
        let fs = DomainFS(client: fake, remoteName: "outer", entries: entries)
        let target = try await fs.shareLinkLocation("in/g/a.pdf")
        #expect(target == ("gdrive:Work", "a.pdf"))
    }

    @Test func shareLinkLocationTakesOneMoreHopThroughAnUnroutedCombine() async throws {
        let fake = FakeDomainRclone()
        fake.stubCombineUpstreams(fs: "work:", result: .success([CombineUpstream(folder: "docs", target: "gdrive:Work")]))
        let fs = DomainFS(client: fake, remoteName: "#clouds", entries: Self.cloudsEntries.filter { $0.key == "#clouds" })
        let target = try await fs.shareLinkLocation("work/docs/a.pdf")
        #expect(target == ("gdrive:Work", "a.pdf"))
    }

    @Test func shareLinkLocationRefusesTopLevelFolders() async {
        let fs = DomainFS(client: FakeDomainRclone(), remoteName: "#clouds", entries: Self.cloudsEntries)
        await #expect(throws: DomainFSRefusal.fixedTopLevel) { _ = try await fs.shareLinkLocation("a") }
        await #expect(throws: DomainFSRefusal.unknownFolder) { _ = try await fs.shareLinkLocation("nope/x") }
    }

    // MARK: - Google document modes

    @Test func resolvedFinderReadsTheModeFile() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("domainfs-modes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let caps = CloudCapabilities(url: dir.appendingPathComponent("capabilities.json"))
        try caps.replace(with: [
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
        ])

        let modesURL = dir.appendingPathComponent("google-documents.json")
        try Data(#"{"gdrive":"links"}"#.utf8).write(to: modesURL, options: .atomic)
        let store = GoogleDocumentModeStore(url: modesURL)

        let withStore = try DomainFS.resolvedFinder(
            client: FakeDomainRclone(),
            remoteName: "gdrive",
            capabilities: caps,
            documentModes: store
        )
        #expect(try withStore.location("a").fs.contains("export_formats='webloc'"))

        let withoutStore = try DomainFS.resolvedFinder(
            client: FakeDomainRclone(),
            remoteName: "gdrive",
            capabilities: caps,
            documentModes: nil
        )
        #expect(try withoutStore.location("a").fs.contains("export_formats='docx,xlsx,pptx,svg,webloc'"))
    }

    @Test func aDocumentListedAsALinkKeepsTheReadOnlyRules() async throws {
        let fake = FakeDomainRclone()
        let linksFs = "gdrive,export_formats='webloc',formats='',import_formats='':"
        let document = FileItem(
            path: "Report.webloc",
            name: "Report.webloc",
            size: 120,
            mimeType: "application/x-link-webloc",
            modTime: nil,
            isDir: false,
            fileID: "doc-1",
            qualifiedRemotePath: "Report.webloc",
            hashes: nil
        )
        let uploaded = FileItem(
            path: "Bookmark.webloc",
            name: "Bookmark.webloc",
            size: 120,
            mimeType: "application/x-link-webloc",
            modTime: nil,
            isDir: false,
            fileID: "file-2",
            qualifiedRemotePath: "Bookmark.webloc",
            hashes: ["md5": "d41d8cd98f00b204e9800998ecf8427e"]
        )
        fake.stubList(fs: linksFs, remote: "", result: .success([document, uploaded]))

        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
        ]
        let domainFS = DomainFS(
            client: fake,
            remoteName: "gdrive",
            entries: entries,
            applyingOverrides: true,
            documentModes: GoogleDocumentModes(recorded: ["gdrive": .links])
        )
        let (files, leaf) = try await domainFS.listWithLeaf("")
        #expect(files.count == 2)
        #expect(leaf.backendType == "drive")
        #expect(leaf.requestsMD5)

        let listedDoc = try #require(files.first { $0.name == "Report.webloc" })
        #expect(leaf.isServiceDocument(listedDoc, md5Requested: true))
        #expect(leaf.isLinkExport(listedDoc))
        #expect(ServiceDocumentPolicy.allowsRename(from: "Report.webloc", to: "Plan.webloc", mimeType: listedDoc.mimeType))
        #expect(!ServiceDocumentPolicy.allowsRename(from: "Report.webloc", to: "Report.docx", mimeType: listedDoc.mimeType))
        let docState = ServiceDocumentItemState(file: listedDoc, backendType: leaf.backendType, md5Requested: true)
        #expect(!docState.fileCapabilities.contains(.allowsWriting))
        #expect(!docState.fileCapabilities.contains(.allowsDeleting))

        let listedBookmark = try #require(files.first { $0.name == "Bookmark.webloc" })
        #expect(!leaf.isServiceDocument(listedBookmark, md5Requested: true))
        #expect(!leaf.isLinkExport(listedBookmark))
        let bookmarkState = ServiceDocumentItemState(file: listedBookmark, backendType: leaf.backendType, md5Requested: true)
        #expect(bookmarkState.fileCapabilities.contains(.allowsWriting))
        #expect(bookmarkState.fileCapabilities.contains(.allowsDeleting))
    }

    @Test func searchAndShareLinkInOneLocationFollowEachMembersMode() async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
            "myalias": .init(shareLinks: true, backendType: "alias", aliasTarget: "gdrive:Base", schemaVersion: 1),
            "unrouted": .init(shareLinks: false, fixedTopLevel: false, backendType: "combine", schemaVersion: 1),
            OneLocation.domain: .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["gdrive": "gdrive:", "myalias": "myalias:", "unrouted": "unrouted:"],
                backendType: "combine",
                schemaVersion: 1
            ),
        ]
        let fake = FakeDomainRclone()
        fake.stubCombineUpstreams(fs: "unrouted:", result: .success([CombineUpstream(folder: "a", target: "myalias:")]))
        let modes = GoogleDocumentModes(recorded: [
            "myalias": .links,
            "gdrive": .copies,
            "unrouted": .links,
        ])
        let domainFS = DomainFS(
            client: fake,
            remoteName: OneLocation.domain,
            entries: entries,
            applyingOverrides: true,
            documentModes: modes
        )

        _ = try await domainFS.searchHits("q") { _, _ in }
        #expect(fake.calls.contains(.search(fs: "gdrive,export_formats='webloc',formats='',import_formats='':Base", query: "q")))
        #expect(fake.calls.contains(.search(fs: "gdrive,export_formats='docx,xlsx,pptx,svg,webloc',formats='',import_formats='':", query: "q")))

        let hop = try await domainFS.shareLinkLocation("unrouted/a/x")
        #expect(hop.fs == "gdrive,export_formats='webloc',formats='',import_formats='':Base")
        #expect(hop.remote == "x")
    }
}

/// The fs strings `DomainFS` hands rclone, and the hashes it asks for.
@Suite("DomainFS fs strings")
struct DomainFSStringTests {
    private static func typed(_ type: String, alias: String? = nil) -> CloudCapabilities.Entry {
        .init(shareLinks: false, backendType: type, aliasTarget: alias, schemaVersion: 1)
    }

    private static func combine(_ targets: [String: String]) -> CloudCapabilities.Entry {
        .init(shareLinks: false, fixedTopLevel: true, memberTargets: targets, backendType: "combine", schemaVersion: 1)
    }

    private static let entries: [String: CloudCapabilities.Entry] = [
        "gdrive": typed("drive"),
        "s3": typed("s3"),
        "crypt1": typed("crypt"),
        "myalias": typed("alias", alias: "gdrive:Base"),
        "comb": combine([
            "w": "gdrive:Work", "p": "gdrive:Personal", "a": "myalias:", "c": "crypt1:",
            "otf": ":s3,provider=AWS:bkt", "l": "/Volumes/x", "s": "s3:b", "n": "n1:",
        ]),
        "n1": combine(["m": "n2:"]),
        "n2": combine(["m": "n3:"]),
        "n3": combine(["m": "gdrive:Deep"]),
        "toN1": typed("alias", alias: "n1:"),
        "outer": combine(["in": "comb,x=y:"]),
        "mix": combine(["g": "gdrive:", "s": "s3:b"]),
        "outerMix": combine(["x": "mix:"]),
        "combAlias": typed("alias", alias: "comb:w/Reports"),
        "unrouted": .init(shareLinks: false, fixedTopLevel: false, backendType: "combine", schemaVersion: 1),
        OneLocation.domain: combine(["comb": "comb:", "gdrive": "gdrive:"]),
    ]

    private static let exports = MemberLeafTests.exports
    private static let links = MemberLeafTests.links

    /// The strings a build without overrides produced, with overrides off: (remote, path, fs, remote inside fs).
    @Test(arguments: [
        ("gdrive", "a/b", "gdrive:", "a/b"),
        ("myalias", "a", "myalias:", "a"),
        ("crypt1", "a", "crypt1:", "a"),
        ("comb", "w/a", "gdrive:Work", "a"),
        ("comb", "a/x", "myalias:", "x"),
        ("comb", "c/x", "crypt1:", "x"),
        ("comb", "otf/x", ":s3,provider=AWS:bkt", "x"),
        ("comb", "l/x", "/Volumes/x", "x"),
        ("comb", "n/m/m/m/x", "gdrive:Deep", "x"),
        ("outer", "in/w/x", "gdrive:Work", "x"),
        (OneLocation.domain, "comb/w/x", "gdrive:Work", "x"),
        (OneLocation.domain, "gdrive/x", "gdrive:", "x"),
    ] as [(String, String, String, String)])
    func overridesOffKeepTodaysStrings(remote: String, path: String, fs: String, inside: String) async throws {
        let fake = FakeDomainRclone()
        let domainFS = DomainFS(client: fake, remoteName: remote, entries: Self.entries)
        let location = try domainFS.location(path)
        #expect(location.fs == fs)
        #expect(location.remote == inside)
        _ = try await domainFS.item(path)
        _ = try await domainFS.list(path)
        #expect(fake.calls.map(\.fs) == [fs, fs])
    }

    @Test func everyCallOnOneMemberGetsTheSameString() async throws {
        let fake = FakeDomainRclone()
        let domainFS = DomainFS(client: fake, remoteName: "comb", entries: Self.entries, applyingOverrides: true)
        let expected = "gdrive,\(Self.exports):Work"
        #expect(try domainFS.location("w/a").fs == expected)
        _ = try await domainFS.list("w")
        _ = try await domainFS.item("w/a")
        let link = try await domainFS.shareLinkLocation("w/a")
        #expect(link.fs == expected)
        #expect(link.remote == "a")
        _ = try await domainFS.searchHits("q") { _, _ in }
        #expect(fake.calls.contains(.listFiles(fs: expected, remote: "", timeout: DomainFS.listTimeout)))
        #expect(fake.calls.contains(.item(fs: expected, remote: "a")))
        #expect(fake.calls.contains(.search(fs: expected, query: "q")))
        // Two folders of one Drive: the same config string, so a server-side move.
        let source = try RcloneConnectionString(parsing: domainFS.location("w/a").fs)
        let destination = try RcloneConnectionString(parsing: domainFS.location("p/b").fs)
        #expect(source.configString == destination.configString)
        #expect(source.path == "Work")
        #expect(destination.path == "Personal")
    }

    @Test func plainAndFinderDifferOnlyByOverrides() throws {
        let plain = DomainFS.plain(client: FakeDomainRclone(), remoteName: "comb", capabilities: nil)
        let routedPlain = DomainFS(client: FakeDomainRclone(), remoteName: "comb", entries: Self.entries)
        let finder = DomainFS(client: FakeDomainRclone(), remoteName: "comb", entries: Self.entries, applyingOverrides: true)
        #expect(!plain.isRouted)
        // A Drive member: the same string once the injected keys are stripped.
        #expect(DriveFinderFS.stripInjectedKeys(try finder.location("w/a").fs) == (try routedPlain.location("w/a").fs))
        // Through an alias the overrides land on the leaf (the alias leaf rule).
        #expect(DriveFinderFS.stripInjectedKeys(try finder.location("a/x").fs) == "gdrive:Base")
        #expect(try routedPlain.location("a/x").fs == "myalias:")
        // Anything else is untouched.
        for path in ["c/x", "s/x", "otf/x", "l/x"] {
            #expect(try finder.location(path) == routedPlain.location(path))
        }
    }

    @Test func aliasLeafRuleThroughFinder() throws {
        let finder = DomainFS(client: FakeDomainRclone(), remoteName: "myalias", entries: Self.entries, applyingOverrides: true)
        #expect(try finder.location("x").qualified == "gdrive,\(Self.exports):Base/x")
        #expect(try finder.location("x", trashing: true).qualified == "gdrive,\(Self.exports),use_trash='true':Base/x")
        let plain = DomainFS(client: FakeDomainRclone(), remoteName: "myalias", entries: Self.entries)
        #expect(try plain.location("x").qualified == "myalias:x")
    }

    @Test func md5OnlyForDriveLeaves() async throws {
        let fake = FakeDomainRclone()
        let domainFS = DomainFS(client: fake, remoteName: "comb", entries: Self.entries)
        _ = try await domainFS.list("w")
        _ = try await domainFS.list("s")
        _ = try await domainFS.item("a/x")
        _ = try await domainFS.item("c/x")
        _ = try await domainFS.list("n/m")
        #expect(fake.hashTypes["gdrive:Work"] == ["md5"])
        #expect(fake.hashTypes["myalias:"] == ["md5"])
        #expect(fake.hashTypes["s3:b"] == [])
        #expect(fake.hashTypes["crypt1:"] == [])

        let search = FakeDomainRclone()
        _ = try await DomainFS(client: search, remoteName: "comb", entries: Self.entries).searchHits("q") { _, _ in }
        #expect(search.hashTypes["gdrive:Work"] == ["md5"])
        #expect(search.hashTypes["myalias:"] == ["md5"])
        #expect(search.hashTypes["s3:b"] == [])
        #expect(search.hashTypes["gdrive:Deep"] == ["md5"])
        #expect(search.hashTypes["n1:"] == nil)
    }

    @Test func rawAllDriveCombineThroughAliasRequestsMD5() async throws {
        // Standalone unrouted alias domain pointing at an all-Drive combine root.
        let standalone = FakeDomainRclone()
        standalone.stubSearch(fs: "toN1:", result: .success([DomainFSTests.makeFile(path: "m/m/m/Doc.webloc")]))
        let standaloneHits = try await DomainFS(client: standalone, remoteName: "toN1", entries: Self.entries)
            .searchHits("Doc") { _, _ in }
        #expect(standalone.calls.contains(.search(fs: "toN1:", query: "Doc")))
        #expect(standalone.hashTypes["toN1:"] == ["md5"])
        #expect(standaloneHits.map(\.file.path) == ["m/m/m/Doc.webloc"])
        #expect(standaloneHits.map(\.md5Requested) == [true])

        // Same alias as a member of a routed combine stays raw and still requests MD5.
        var entries = Self.entries
        entries["host"] = Self.combine(["d": "toN1:"])
        let member = FakeDomainRclone()
        member.stubSearch(fs: "toN1:", result: .success([DomainFSTests.makeFile(path: "m/m/m/Doc.webloc")]))
        let memberHits = try await DomainFS(client: member, remoteName: "host", entries: entries)
            .searchHits("Doc") { _, _ in }
        #expect(member.calls.contains(.search(fs: "toN1:", query: "Doc")))
        #expect(!member.calls.contains(.search(fs: "gdrive:Deep", query: "Doc")))
        #expect(member.hashTypes["toN1:"] == ["md5"])
        #expect(memberHits.map(\.file.path) == ["d/m/m/m/Doc.webloc"])
        #expect(memberHits.map(\.md5Requested) == [true])
    }

    @Test(arguments: [GoogleDocumentMode.links, .copies])
    func oneLocationCombineMemberSearchesEachLeafWithItsMode(mode: GoogleDocumentMode) async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": Self.typed("drive"),
            "s3": Self.typed("s3"),
            "Work": Self.combine(["docs": "gdrive:Work", "pics": "s3:p"]),
            OneLocation.domain: Self.combine(["Work": "Work:"]),
        ]
        let driveFs = mode == .links
            ? "gdrive,\(Self.links):Work"
            : "gdrive,\(Self.exports):Work"
        let docName = mode == .links ? "Report.webloc" : "Report.docx"
        let fake = FakeDomainRclone()
        fake.stubSearch(fs: driveFs, result: .success([DomainFSTests.makeFile(path: docName)]))
        fake.stubSearch(fs: "s3:p", result: .success([DomainFSTests.makeFile(path: "Report.png")]))
        let domainFS = DomainFS(client: fake, remoteName: OneLocation.domain, entries: entries,
                                applyingOverrides: true, documentModes: GoogleDocumentModes(recorded: ["Work": mode]))

        let hits = try await domainFS.searchHits("Report") { _, _ in }
        #expect(!fake.calls.contains(.search(fs: "Work:", query: "Report")))
        #expect(fake.hashTypes[driveFs] == ["md5"])
        #expect(fake.hashTypes["s3:p"] == [])
        let byPath = Dictionary(uniqueKeysWithValues: hits.map { ($0.file.path, $0) })
        #expect(byPath["Work/docs/\(docName)"]?.md5Requested == true)
        #expect(byPath["Work/pics/Report.png"]?.md5Requested == false)

        let folderHits = try await domainFS.searchHits("docs") { _, _ in }.filter(\.file.isDir)
        #expect(folderHits.map(\.file.path) == ["Work/docs"])
        #expect(folderHits.map(\.file.name) == ["docs"])
        #expect(folderHits.allSatisfy { !$0.md5Requested })
    }

    @Test func aNestedMixedCombineAsksMD5OnlyFromItsDriveLeaf() async throws {
        let fake = FakeDomainRclone()
        _ = try await DomainFS(client: fake, remoteName: "outerMix", entries: Self.entries).searchHits("q") { _, _ in }
        #expect(!fake.calls.contains(.search(fs: "mix:", query: "q")))
        #expect(fake.hashTypes["gdrive:"] == ["md5"])
        #expect(fake.hashTypes["s3:b"] == [])
    }

    @Test func unroutedDomainLeavesARoutedMemberCombineToRclone() async throws {
        let fake = FakeDomainRclone()
        fake.stubCombineUpstreams(fs: "unrouted:", result: .success([CombineUpstream(folder: "x", target: "mix:")]))
        fake.stubSearch(fs: "mix:", result: .success([DomainFSTests.makeFile(path: "g/Report.docx")]))
        let hits = try await DomainFS(client: fake, remoteName: "unrouted", entries: Self.entries)
            .searchHits("Report") { _, _ in }
        #expect(fake.calls.contains(.search(fs: "mix:", query: "Report")))
        #expect(!fake.calls.contains(.search(fs: "gdrive:", query: "Report")))
        #expect(!fake.calls.contains(.search(fs: "s3:b", query: "Report")))
        #expect(fake.hashTypes["mix:"] == [])
        #expect(hits.map(\.file.path) == ["x/g/Report.docx"])
        #expect(hits.map(\.md5Requested) == [false])
    }

    @Test func partialFailureInNestedCombineReportsCompoundFolderAndKeepsSiblingHits() async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": Self.typed("drive"),
            "s3": Self.typed("s3"),
            "Work": Self.combine(["docs": "gdrive:Work", "pics": "s3:p"]),
            OneLocation.domain: Self.combine(["Work": "Work:"]),
        ]
        let fake = FakeDomainRclone()
        fake.stubSearch(fs: "gdrive:Work", result: .success([DomainFSTests.makeFile(path: "Notes.docx")]))
        fake.stubSearch(fs: "s3:p", result: .failure(FakeSearchError.memberDown))

        let failedFolders = OSAllocatedUnfairLock(initialState: [String]())
        let hits = try await DomainFS(client: fake, remoteName: OneLocation.domain, entries: entries)
            .searchHits("Notes") { folder, _ in
                failedFolders.withLock { $0.append(folder) }
            }
        #expect(failedFolders.withLock { $0 } == ["Work/pics"])
        #expect(hits.map(\.file.path) == ["Work/docs/Notes.docx"])
        #expect(hits.map(\.md5Requested) == [true])
    }

    @Test(arguments: ["adeeper", "zdeep"])
    func sharedFsWithDisagreeingHashTypesRequestsNoHashes(deepFolder: String) async throws {
        var entries: [String: CloudCapabilities.Entry] = [
            "gdrive": Self.typed("drive"),
            "allDrive": Self.combine(["g": "gdrive:"]),
            "allDriveAlias": Self.typed("alias", alias: "allDrive:"),
            "root": Self.combine(["short": "allDriveAlias:", deepFolder: "c1:"]),
        ]
        for i in 1..<MemberRouter.maxHops {
            entries["c\(i)"] = Self.combine([
                i == MemberRouter.maxHops - 1 ? "x" : "m":
                    i == MemberRouter.maxHops - 1 ? "allDriveAlias:" : "c\(i + 1):",
            ])
        }
        let fake = FakeDomainRclone()
        fake.stubSearch(fs: "allDriveAlias:", result: .success([DomainFSTests.makeFile(path: "g/Bookmark.webloc")]))
        let domainFS = DomainFS(client: fake, remoteName: "root", entries: entries)

        // Pin the precondition: one upstream resolves to MD5 and the deep one stops unresolved.
        let upstreams = domainFS.router.searchUpstreams
        #expect(upstreams.first { $0.folder == "short" }?.leaf.hashTypes == MemberLeaf.md5)
        #expect(upstreams.first { $0.folder.hasPrefix("\(deepFolder)/") }?.leaf.hashTypes == [])

        let hits = try await domainFS.searchHits("Bookmark") { _, _ in }
        #expect(fake.hashTypes["allDriveAlias:"] == [])
        let deepPath = ([deepFolder] + Array(repeating: "m", count: MemberRouter.maxHops - 2) + ["x", "g", "Bookmark.webloc"])
            .joined(separator: "/")
        #expect(Set(hits.map(\.file.path)) == ["short/g/Bookmark.webloc", deepPath])
        #expect(hits.allSatisfy { !$0.md5Requested })
    }

    @Test func searchThroughAnAliasIntoACombineAsksForMD5() async throws {
        let fake = FakeDomainRclone()
        _ = try await DomainFS(client: fake, remoteName: "combAlias", entries: Self.entries).searchHits("q") { _, _ in }
        #expect(fake.calls.contains(.search(fs: "combAlias:", query: "q")))
        #expect(fake.hashTypes["combAlias:"] == ["md5"])
    }

    @Test func shareLinkHopOutOfAnUnroutedCombineLandsOnTheLeaf() async throws {
        let fake = FakeDomainRclone()
        fake.stubCombineUpstreams(fs: "unrouted:", result: .success([CombineUpstream(folder: "a", target: "myalias:")]))
        let finder = DomainFS(client: fake, remoteName: "unrouted", entries: Self.entries, applyingOverrides: true)
        let link = try await finder.shareLinkLocation("a/x")
        #expect(link.fs == "gdrive,\(Self.exports):Base")
        #expect(link.remote == "x")
        #expect(fake.calls.contains(.combineUpstreams(fs: "unrouted:")))

        let plain = DomainFS(client: fake, remoteName: "unrouted", entries: Self.entries)
        let plainLink = try await plain.shareLinkLocation("a/x")
        #expect(plainLink.fs == "myalias:")
        #expect(plainLink.remote == "x")
    }

    @Test func hashesSurviveMapping() async throws {
        let fake = FakeDomainRclone()
        let file = FileItem(path: "a", name: "a", size: 1, mimeType: "text/plain", modTime: nil, isDir: false,
                            fileID: nil, qualifiedRemotePath: "a", hashes: ["md5": "abc"])
        fake.stubList(fs: "gdrive:Work", remote: "", result: .success([file]))
        fake.stubItem(fs: "gdrive:Work", remote: "a", result: .success(file))
        let domainFS = DomainFS(client: fake, remoteName: "comb", entries: Self.entries)
        #expect(try await domainFS.list("w").first?.hashes == ["md5": "abc"])
        #expect(try await domainFS.item("w/a")?.hashes == ["md5": "abc"])
    }
}

private extension FakeDomainRclone.Call {
    var fs: String {
        switch self {
        case .listFiles(let fs, _, _), .item(let fs, _), .search(let fs, _), .combineUpstreams(let fs): fs
        }
    }
}
