import Foundation
import Testing
@testable import RcloneKit

/// Dedicated transport for `CombineUpstreamsTests` so concurrent suites never
/// share `config/get` state.
private final class CombineUpstreamsURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var configs: [String: String] = [:]

    static func setConfigs(_ newConfigs: [String: String]) {
        lock.withLock { configs = newConfigs }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url ?? URL(string: "http://127.0.0.1")!
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let name = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["name"] as? String
        let json: String = Self.lock.withLock {
            name.flatMap { Self.configs[$0] } ?? "{}"
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("CombineUpstreams", .serialized)
struct CombineUpstreamsTests {
    private func client(configs: [String: String]) -> RcloneClient {
        CombineUpstreamsURLProtocol.setConfigs(configs)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CombineUpstreamsURLProtocol.self]
        return RcloneClient(port: 5572, session: URLSession(configuration: config))
    }

    // MARK: - parse

    @Test func parseHandlesPlainQuotedEscapedAndMalformedTokens() {
        #expect(
            CombineUpstreams.parse("tax=tax: gdrive=gdrive: nimbus-mg=nimbus-mg:") == [
                CombineUpstream(folder: "tax", target: "tax:"),
                CombineUpstream(folder: "gdrive", target: "gdrive:"),
                CombineUpstream(folder: "nimbus-mg", target: "nimbus-mg:"),
            ]
        )
        #expect(
            CombineUpstreams.parse("   a=a:    b=b:Docs   ") == [
                CombineUpstream(folder: "a", target: "a:"),
                CombineUpstream(folder: "b", target: "b:Docs"),
            ]
        )
        #expect(
            CombineUpstreams.parse(#"gdrive=gdrive: "my docs=My Drive:a b""#) == [
                CombineUpstream(folder: "gdrive", target: "gdrive:"),
                CombineUpstream(folder: "my docs", target: "My Drive:a b"),
            ]
        )
        #expect(
            CombineUpstreams.parse(#""weird=alpha:o'reilly, ""co""""#) == [
                CombineUpstream(folder: "weird", target: #"alpha:o'reilly, "co""#),
            ]
        )
        // Target with `=` splits at the first `=`.
        #expect(
            CombineUpstreams.parse("a=s3,profile=x:b") == [
                CombineUpstream(folder: "a", target: "s3,profile=x:b"),
            ]
        )
        // Invalid tokens (no `=`, empty folder/target, `/` in folder) are skipped.
        #expect(
            CombineUpstreams.parse("noequals =gdrive: empty= bad/dir=gdrive: ok=s3:bucket") == [
                CombineUpstream(folder: "ok", target: "s3:bucket"),
            ]
        )
        // Duplicate folder names keep the first upstream.
        #expect(
            CombineUpstreams.parse("dup=gdrive: dup=s3: other=b2:") == [
                CombineUpstream(folder: "dup", target: "gdrive:"),
                CombineUpstream(folder: "other", target: "b2:"),
            ]
        )
        // Splits on space only, not tabs.
        #expect(
            CombineUpstreams.parse("a\tb=gdrive:") == [
                CombineUpstream(folder: "a\tb", target: "gdrive:"),
            ]
        )
        #expect(CombineUpstreams.parse("").isEmpty)
    }

    @Test func splitSpaceSepListHandlesQuotingAndUnclosedQuotes() {
        #expect(
            CombineUpstreams.splitSpaceSepList("tax=tax: gdrive=gdrive: nimbus-mg=nimbus-mg: files=files:")
                == ["tax=tax:", "gdrive=gdrive:", "nimbus-mg=nimbus-mg:", "files=files:"]
        )
        #expect(
            CombineUpstreams.splitSpaceSepList("\"My Drive=My Drive:\" alpha=alpha:")
                == ["My Drive=My Drive:", "alpha=alpha:"]
        )
        #expect(
            CombineUpstreams.splitSpaceSepList("\"weird=alpha:o'reilly, \"\"co\"\"\"")
                == ["weird=alpha:o'reilly, \"co\""]
        )
        #expect(CombineUpstreams.splitSpaceSepList("") == [])
        #expect(CombineUpstreams.splitSpaceSepList("   a=a:   b=b:  ") == ["a=a:", "b=b:"])
        // Unclosed quote keeps the rest as one token without crashing.
        #expect(
            CombineUpstreams.splitSpaceSepList("a=a: \"My Drive=My Drive:Docs")
                == ["a=a:", "My Drive=My Drive:Docs"]
        )
    }

    // MARK: - format

    @Test func formatQuotesWhenNeededAndRoundTripsThroughParse() {
        #expect(CombineUpstreams.format([]) == "")
        #expect(
            CombineUpstreams.format([
                CombineUpstream(folder: "tax", target: "tax:"),
                CombineUpstream(folder: "gdrive", target: "gdrive:Docs"),
                CombineUpstream(folder: "sftp", target: "sftp:/srv/data"),
            ]) == "tax=tax: gdrive=gdrive:Docs sftp=sftp:/srv/data"
        )
        // Exact quoting cases: spaces, `"`, backtick, leading/trailing whitespace, `=` in target.
        #expect(
            CombineUpstreams.format([
                CombineUpstream(folder: "my docs", target: "My Drive:a b"),
                CombineUpstream(folder: "plain", target: "s3:bucket"),
            ]) == #""my docs=My Drive:a b" plain=s3:bucket"#
        )
        #expect(
            CombineUpstreams.format([
                CombineUpstream(folder: "quoted", target: #"gdrive:say "hi""#),
            ]) == #""quoted=gdrive:say ""hi""""#
        )
        #expect(
            CombineUpstreams.format([
                CombineUpstream(folder: "notes", target: "gdrive:my`folder"),
            ]) == #""notes=gdrive:my`folder""#
        )
        #expect(
            CombineUpstreams.format([
                CombineUpstream(folder: "nbsp", target: "gdrive:trail\u{00A0}"),
                CombineUpstream(folder: "\tlead", target: "gdrive:"),
            ]) == "\"nbsp=gdrive:trail\u{00A0}\" \"\tlead=gdrive:\""
        )
        #expect(
            CombineUpstreams.format([
                CombineUpstream(folder: "eq", target: "s3:a=b"),
            ]) == "eq=s3:a=b"
        )

        // Round-trip through `parse` for all cases (spaces, `"`, backtick, leading/trailing whitespace,
        // `=` in target, subfolders with and without leading `/`).
        let cases: [CombineUpstream] = [
            CombineUpstream(folder: "plain", target: "tax:"),
            CombineUpstream(folder: "my docs", target: "My Drive:Work/2026"),
            CombineUpstream(folder: "abs", target: "sftp:/srv/data"),
            CombineUpstream(folder: "root", target: "sftp:/"),
            CombineUpstream(folder: "quoted", target: #"gdrive:say "hi""#),
            CombineUpstream(folder: "tick", target: "gdrive:my`folder"),
            CombineUpstream(folder: "eq", target: "s3:2026=Q1"),
            CombineUpstream(folder: "trail", target: "gdrive:end\u{00A0}"),
            CombineUpstream(folder: "\tlead", target: "gdrive:sub"),
        ]
        let formatted = CombineUpstreams.format(cases)
        #expect(CombineUpstreams.parse(formatted) == cases)

        // Invariants for valid folder names (no `"` or backtick in folder):
        // no output starts with `"""` even when targets contain `"`,
        // and any output with a backtick contains a `"`.
        let validFolderCases: [[CombineUpstream]] = [
            [CombineUpstream(folder: "a", target: #"gdrive:"lead""#)],
            [CombineUpstream(folder: "notes", target: "gdrive:a`b")],
            [CombineUpstream(folder: "plain", target: "s3:"), CombineUpstream(folder: "tick", target: "local:/tmp/`x")],
        ]
        for upstreams in validFolderCases {
            let output = CombineUpstreams.format(upstreams)
            #expect(!output.hasPrefix(#"""""#))
            if output.contains("`") {
                #expect(output.contains("\""))
            }
            #expect(CombineUpstreams.parse(output) == upstreams)
        }
    }

    // MARK: - locate

    @Test func locateSplitsMemberFolderAndInnerPath() {
        let upstreams = [
            CombineUpstream(folder: "gdrive", target: "gdrive:"),
            CombineUpstream(folder: "docs", target: "gdrive:Docs"),
        ]
        #expect(CombineUpstreams.locate("", in: upstreams) == nil)
        #expect(CombineUpstreams.locate("gdrive", in: upstreams) == nil)
        #expect(CombineUpstreams.locate("gdrive/", in: upstreams) == nil)
        #expect(CombineUpstreams.locate("unknown/file.txt", in: upstreams) == nil)

        let plain = CombineUpstreams.locate("gdrive/a/b.txt", in: upstreams)
        #expect(plain?.upstream == CombineUpstream(folder: "gdrive", target: "gdrive:"))
        #expect(plain?.remote == "a/b.txt")

        let subpath = CombineUpstreams.locate("docs/sub/report.pdf", in: upstreams)
        #expect(subpath?.upstream == CombineUpstream(folder: "docs", target: "gdrive:Docs"))
        #expect(subpath?.remote == "sub/report.pdf")
    }

    // MARK: - remoteName(ofTarget:)

    @Test func remoteNameParsesTargetsAndRejectsLocalAndOnTheFly() {
        #expect(CombineUpstreams.remoteName(ofTarget: "gdrive:") == "gdrive")
        #expect(CombineUpstreams.remoteName(ofTarget: "gdrive:Docs") == "gdrive")
        #expect(CombineUpstreams.remoteName(ofTarget: "My Drive:a b") == "My Drive")
        #expect(CombineUpstreams.remoteName(ofTarget: "gdrive,opt=x:") == "gdrive")
        #expect(CombineUpstreams.remoteName(ofTarget: "s3,profile=a/b:bucket") == "s3")
        #expect(CombineUpstreams.remoteName(ofTarget: "a:") == "a")
        #expect(CombineUpstreams.remoteName(ofTarget: "a:sub") == "a")
        #expect(CombineUpstreams.remoteName(ofTarget: "s,shared_with_me=true:/vault") == "s")
        #expect(CombineUpstreams.remoteName(ofTarget: "C,opt=x:\\Users") == "C")

        #expect(CombineUpstreams.remoteName(ofTarget: "a/b:x") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "backups/daily:ro") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "~/x") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "/x") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: ":s3:b") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: ":memory:") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "nocolon") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "C:\\Users") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "C:/Users") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "g:/Docs") == nil)
        #expect(CombineUpstreams.remoteName(ofTarget: "backups\\daily:ro") == nil)
    }

    // MARK: - qualified

    @Test func qualifiedPrefixesPathAndPreservesFileMetadata() {
        let mod = Date(timeIntervalSince1970: 1_700_000_000)
        let original = FileItem(
            path: "sub/report.pdf",
            name: "report.pdf",
            size: 1_234,
            mimeType: "application/pdf",
            modTime: mod,
            isDir: false,
            fileID: "id-42",
            qualifiedRemotePath: "gdrive:sub/report.pdf"
        )
        let rewritten = CombineUpstreams.qualified(original, folder: "gdrive", remoteName: "clouds")
        #expect(rewritten.path == "gdrive/sub/report.pdf")
        #expect(rewritten.qualifiedRemotePath == "clouds:gdrive/sub/report.pdf")
        #expect(rewritten.name == "report.pdf")
        #expect(rewritten.size == 1_234)
        #expect(rewritten.mimeType == "application/pdf")
        #expect(rewritten.modTime == mod)
        #expect(rewritten.isDir == false)
        #expect(rewritten.fileID == "id-42")
    }

    // MARK: - combineUpstreams(fs:)

    @Test func combineUpstreamsFollowsAliasesAndRejectsSubpathsAndWrappers() async throws {
        let client = client(configs: [
            "clouds": #"{"type": "combine", "upstreams": "gdrive=gdrive: docs=gdrive:Docs"}"#,
            "aliasRoot": #"{"type": "alias", "remote": "clouds:"}"#,
            "aliasSub": #"{"type": "alias", "remote": "clouds:gdrive"}"#,
            "vault": #"{"type": "crypt", "remote": "clouds:"}"#,
            "gdrive": #"{"type": "drive"}"#,
            "loopA": #"{"type": "alias", "remote": "loopB:"}"#,
            "loopB": #"{"type": "alias", "remote": "loopA:"}"#,
        ])
        let expected = [
            CombineUpstream(folder: "gdrive", target: "gdrive:"),
            CombineUpstream(folder: "docs", target: "gdrive:Docs"),
        ]

        #expect(try await client.combineUpstreams(fs: "clouds:") == expected)
        #expect(try await client.combineUpstreams(fs: "aliasRoot:") == expected)
        #expect(try await client.combineUpstreams(fs: "aliasSub:") == nil)
        #expect(try await client.combineUpstreams(fs: "vault:") == nil)
        #expect(try await client.combineUpstreams(fs: "gdrive:") == nil)
        #expect(try await client.combineUpstreams(fs: "clouds:gdrive") == nil)
        #expect(try await client.combineUpstreams(fs: "~/local") == nil)
        #expect(try await client.combineUpstreams(fs: "loopA:") == nil)
    }

    // MARK: - publicLinkLocation

    @Test func publicLinkLocationResolvesCombineMembersAndLeavesOthersUnchanged() async throws {
        let client = client(configs: [
            "clouds": #"{"type": "combine", "upstreams": "gdrive=gdrive: docs=gdrive:Docs sub=inner:"}"#,
            "inner": #"{"type": "combine", "upstreams": "a=gdrive:"}"#,
            "gdrive": #"{"type": "drive"}"#,
        ])

        let inMember = try await client.publicLinkLocation(fs: "clouds:", remote: "gdrive/a/b.pdf")
        #expect(inMember.fs == "gdrive:")
        #expect(inMember.remote == "a/b.pdf")

        let inSubpathMember = try await client.publicLinkLocation(fs: "clouds:", remote: "docs/notes.txt")
        #expect(inSubpathMember.fs == "gdrive:Docs")
        #expect(inSubpathMember.remote == "notes.txt")

        // Top-level folder stays unchanged.
        let topFolder = try await client.publicLinkLocation(fs: "clouds:", remote: "gdrive")
        #expect(topFolder.fs == "clouds:")
        #expect(topFolder.remote == "gdrive")

        // Non-combine stays unchanged.
        let plain = try await client.publicLinkLocation(fs: "gdrive:", remote: "a/b.pdf")
        #expect(plain.fs == "gdrive:")
        #expect(plain.remote == "a/b.pdf")

        // Nested combine keeps one hop (out of scope; does not loop).
        let nested = try await client.publicLinkLocation(fs: "clouds:", remote: "sub/a/file.txt")
        #expect(nested.fs == "inner:")
        #expect(nested.remote == "a/file.txt")
    }

    // MARK: - search

    private struct FakeSearchError: Error, Equatable {
        let message: String
    }

    private func file(_ path: String, isDir: Bool = false) -> FileItem {
        FileItem(
            path: path,
            name: (path as NSString).lastPathComponent,
            size: isDir ? 0 : 10,
            mimeType: isDir ? "inode/directory" : "text/plain",
            modTime: Date(timeIntervalSince1970: 1_700_000_000),
            isDir: isDir,
            fileID: nil,
            qualifiedRemotePath: path
        )
    }

    @Test func searchSkipsOneFailingMemberAndMergesSortedResults() async throws {
        let upstreams = [
            CombineUpstream(folder: "gdrive", target: "gdrive:"),
            CombineUpstream(folder: "broken", target: "broken:"),
            CombineUpstream(folder: "docs", target: "s3:Docs"),
        ]
        let failures = LockedBox<[String]>([])

        let results = try await CombineUpstreams.search(
            upstreams: upstreams,
            query: "report",
            remoteName: "clouds",
            search: { fs, _ in
                switch fs {
                case "gdrive:": return [file("2026/zebra-report.pdf"), file("alpha-report.txt")]
                case "broken:": throw FakeSearchError(message: "offline")
                case "s3:Docs": return [file("mid-report.md")]
                default: return []
                }
            },
            onMemberFailure: { upstream, _ in
                failures.withLock { $0.append(upstream.folder) }
            }
        )

        #expect(failures.value == ["broken"])
        #expect(results.map(\.name) == ["alpha-report.txt", "mid-report.md", "zebra-report.pdf"])
        #expect(results.map(\.path) == [
            "gdrive/alpha-report.txt",
            "docs/mid-report.md",
            "gdrive/2026/zebra-report.pdf",
        ])
        #expect(results.map(\.qualifiedRemotePath) == [
            "clouds:gdrive/alpha-report.txt",
            "clouds:docs/mid-report.md",
            "clouds:gdrive/2026/zebra-report.pdf",
        ])
    }

    @Test func searchThrowsWhenEveryMemberFailsAndReturnsNoFolderMatches() async {
        let upstreams = [
            CombineUpstream(folder: "tax", target: "tax:"),
            CombineUpstream(folder: "gdrive", target: "gdrive:"),
        ]
        let failures = LockedBox<Int>(0)

        await #expect(throws: FakeSearchError.self) {
            _ = try await CombineUpstreams.search(
                upstreams: upstreams,
                query: "tax",
                remoteName: "clouds",
                search: { fs, _ in throw FakeSearchError(message: "\(fs) down") },
                onMemberFailure: { _, _ in failures.withLock { $0 += 1 } }
            )
        }
        #expect(failures.value == 2)
    }

    @Test func searchIncludesMatchingTopLevelFolderNamesWithNilModTime() async throws {
        let upstreams = [
            CombineUpstream(folder: "Tax Docs", target: "tax:"),
            CombineUpstream(folder: "gdrive", target: "gdrive:"),
        ]
        let results = try await CombineUpstreams.search(
            upstreams: upstreams,
            query: "tax",
            remoteName: "clouds",
            search: { fs, _ in
                fs == "gdrive:" ? [file("notes/tax-2026.pdf")] : []
            },
            onMemberFailure: { _, _ in Issue.record("unexpected failure") }
        )

        #expect(results.map(\.path) == ["Tax Docs", "gdrive/notes/tax-2026.pdf"])
        #expect(results[0].isDir == true)
        #expect(results[0].modTime == nil)
        #expect(results[0].qualifiedRemotePath == "clouds:Tax Docs")
    }

    @Test func searchReportsEachCompoundFolderOnceByItsLastComponent() async throws {
        let upstreams = [
            CombineUpstream(folder: "Work/docs", target: "d:"),
            CombineUpstream(folder: "Work/pics", target: "p:"),
            CombineUpstream(folder: "gdrive", target: "g:"),
        ]
        func folders(_ query: String) async throws -> [FileItem] {
            try await CombineUpstreams.search(
                upstreams: upstreams, query: query, remoteName: "clouds",
                search: { _, _ in [] }, onMemberFailure: { _, _ in Issue.record("unexpected failure") }
            )
        }
        let work = try await folders("work")
        #expect(work.map(\.path) == ["Work"])
        #expect(work.map(\.name) == ["Work"])
        #expect(work.first?.isDir == true)

        let docs = try await folders("docs")
        #expect(docs.map(\.path) == ["Work/docs"])
        #expect(docs.map(\.name) == ["docs"])
        #expect(docs.map(\.qualifiedRemotePath) == ["clouds:Work/docs"])

        #expect(try await folders("/").isEmpty)
        #expect(try await folders("k/d").isEmpty)
        // "o" matches "Work" and "docs"; sorted by name like every other hit.
        #expect(try await folders("o").map(\.path) == ["Work/docs", "Work"])
    }

    @Test func searchCancellationThrowsCancellationErrorWithoutCallingFailureCallback() async throws {
        let upstreams = [
            CombineUpstream(folder: "fast", target: "fast:"),
            CombineUpstream(folder: "slow", target: "slow:"),
        ]
        let slowStarted = LockedBox<Bool>(false)
        let failureCount = LockedBox<Int>(0)

        let task = Task {
            try await CombineUpstreams.search(
                upstreams: upstreams,
                query: "report",
                remoteName: "clouds",
                search: { fs, _ in
                    if fs == "fast:" { return [file("report.txt")] }
                    slowStarted.withLock { $0 = true }
                    try await Task.sleep(for: .seconds(30))
                    return []
                },
                onMemberFailure: { _, _ in failureCount.withLock { $0 += 1 } }
            )
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while !slowStarted.value, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(slowStarted.value)

        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(failureCount.value == 0)
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) { self._value = value }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.withLock { body(&_value) }
    }
}
