# Finder Search Through Nested Combines Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make Finder search inside a combine that holds another combine (every combine cloud in the one Finder location, and any combine nested in a combine) search each Drive with the same Google document overrides Finder lists it with, so every hit is a name Finder can open.

**Architecture:** Today `DomainFS.searchHits` takes one level of a routed combine's members and lets rclone search an inner combine itself, with the user's own Drive settings. A new `MemberRouter.searchUpstreams` walks the routed domain's folders with the same resolution Finder lists them with (`listing(_:)`), down through nested routed combines to the leaves, giving each leaf a compound folder (`Work/docs`), the fs Finder lists it with, and its leaf backend. A search hit is therefore always a name Finder lists and opens. RcloneKit's `CombineUpstreams.search` learns to report the synthesized folders of compound upstreams (`Work`, `Work/docs`) once each, named by their last component.

**Tech Stack:** Swift 6, Swift Testing, File Provider, RcloneKit (local package), XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-13-google-docs-as-links-design.md`, section "2b: groundwork for links" and decision 5 (each Finder location's mode applies to every Drive inside it). The spec doesn't mention search; this plan closes a gap the 2b review found: the location's mode must also reach Drives that sit inside a nested combine when Finder searches.

## Global Constraints

- Everything under `Nimbus/Shared/` builds for both the app and the File Provider extension.
- `FileItem.name` never contains `/` (File Provider uses it as the filename).
- Expansion happens whether or not overrides apply (`DomainFS.searchHits` is only called by the Finder extension, where `DomainFS.finderAppliesOverrides` is always `true`). Without overrides, the leaves get today's plain fs strings.
- A search hit is exactly what Finder lists and opens: search takes its upstreams from `MemberRouter.listing(_:)`'s own walk, so expansion stops exactly where listing stops (a cycle, `MemberRouter.maxHops`, an alias hop, an unrouted combine); there the raw target is searched, as today.
- An unrouted combine domain (Finder lists it entirely through rclone's own combine) is not expanded: the upstreams rclone reports for it are resolved one level, as today.
- If two upstreams share one fs but need different hash types, that fs is asked for none; a hit's `md5Requested` is what was actually sent for its upstream's fs.
- Each leaf takes its Google document mode from `router.location(ofDomainPath: <compound folder>)` (the first component in `#clouds`, else the domain).
- The app's own view (browser, `SearchViewModel`, Export As…) doesn't change: none of it calls `DomainFS.searchHits` or `CombineUpstreams.search`.
- No new user-visible strings.
- App tests: `xcodebuild -project Nimbus/Nimbus.xcodeproj -scheme Nimbus -destination 'platform=macOS' test -skip-testing:NimbusTests/RcloneConfigMachineTests`, with `CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO` when there is no signing team. A single suite: `-only-testing:NimbusTests/<Suite>`. RcloneKit: `cd RcloneKit && swift test`.
- Snapshot tests can fail on machines whose rendering differs from the reference images; those failures are not this plan's.
- No new files are expected. If one is added: `cd Nimbus && xcodegen generate && git checkout -- FileProviderExtension/Info.plist Nimbus.xcodeproj/xcshareddata`, and commit the regenerated `project.pbxproj`.
- Commit messages: Conventional Commits, American spelling.

## Review Focus

1. **A combine cloud inside the one Finder location, in *links***: searching finds `Report.webloc` at `Work/docs/Report.webloc`, never `Report.docx`, and never asks rclone to search `Work:` itself. Pinned in Task 3 (`oneLocationCombineMemberSearchesEachLeafWithItsMode`).
2. **Searching for the name of a combine's own folder** (`Work`, `docs`): one folder hit each, at the right path and named by its last component, not one per child and never a name with `/`. Pinned in Task 1 (`searchReportsEachCompoundFolderOnceByItsLastComponent`) and Task 3.
3. **A combine that contains itself, or a very wide self-reference** (`wideSelf`, 12 members pointing at itself): search must finish at once and search each member as rclone would today, without exponential expansion. Pinned in Task 2 (`cyclesAndChainsStopExpanding`, which also checks every upstream against `listing`).
4. **A mixed inner combine (Drive + S3)**: MD5 is asked only for the Drive leaf, and each hit's `md5Requested` follows the leaf it came from, not the top-level folder. Pinned in Task 3 (`aNestedMixedCombineAsksMD5OnlyFromItsDriveLeaf`).
5. **An unrouted combine domain whose rclone-reported member is a routed combine**: Finder lists it through rclone, so search leaves that member to rclone too. Pinned in Task 3 (`unroutedDomainLeavesARoutedMemberCombineToRclone`).

---

### Task 1: `CombineUpstreams.search` handles compound folders

**Files:**
- Modify: `RcloneKit/Sources/RcloneKit/CombineUpstreams.swift` (`search(upstreams:query:remoteName:search:onMemberFailure:)`, its doc comment)
- Test: `RcloneKit/Tests/RcloneKitTests/CombineUpstreamsTests.swift`

**Interfaces:**
- Produces: `CombineUpstreams.search` accepts upstreams whose `folder` has several components (`"Work/docs"`). Signature unchanged.

Behavior: the folder hits come from every unique prefix of every upstream folder (`"Work/docs"` gives `"Work"` and `"Work/docs"`), each emitted at most once, when its **last component** matches the query (`RemoteSearch.matches`). The hit's `path` is the prefix, `name` the last component, `qualifiedRemotePath` `"\(remoteName):\(prefix)"`, otherwise as today (directory, size 0, nil modTime). Single-component folders behave exactly as today (`searchIncludesMatchingTopLevelFolderNamesWithNilModTime` stays green unchanged).

- [ ] **Step 1: Write the failing test**

```swift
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
```

- [ ] **Step 2: Run it to make sure it fails**

Run: `cd RcloneKit && swift test --filter searchReportsEachCompoundFolderOnceByItsLastComponent`
Expected: FAIL (today it emits `Work/docs` and `Work/pics` named with a `/`, and no `Work`).

- [ ] **Step 3: Implement the folder hits in `CombineUpstreams.search`**

Replace the loop over `upstreams` that builds folder hits; keep everything else. Update the doc comment ("plus every folder of the combine's namespace, top-level or nested, whose own name matches").

- [ ] **Step 4: Run the RcloneKit suite**

Run: `cd RcloneKit && swift test`
Expected: all tests pass.

- [ ] **Step 5: Commit**

```bash
git add RcloneKit
git commit -m "fix(rclonekit): report nested combine folders in a fan-out search"
```

---

### Task 2: `MemberRouter.searchUpstreams`

**Files:**
- Modify: `Nimbus/Shared/MemberRouter.swift`
- Test: `Nimbus/NimbusTests/MemberLeafTests.swift` (new `@Suite("MemberRouter search upstreams")` in the same file, reusing `MemberLeafTests.entries` and its `exports`/`links` strings)

**Interfaces:**
- Produces, in `Nimbus/Shared/MemberRouter.swift`:

```swift
/// One fs a fan-out search asks rclone about.
struct SearchUpstream: Equatable, Sendable {
    let folder: String   // domain folder of `fs`'s root; compound below a nested combine ("Work/docs")
    let fs: String       // the leaf's fs as Finder lists it, or a raw target rclone resolves itself
    let leaf: MemberLeaf // the backend `fs` lands on (its `hashTypes` are what to ask for)
}

extension MemberRouter {
    /// Every member folder of this routed domain, through nested routed combines,
    /// resolved as `listing(_:)` resolves it. Empty when not routed.
    var searchUpstreams: [SearchUpstream]
    /// An unrouted domain's rclone-reported upstreams, resolved one level with
    /// `resolveLeafTarget(_:location:)`, without expansion.
    func searchUpstreams(reportedBy upstreams: [CombineUpstream]) -> [SearchUpstream]
}
```

`searchUpstreams` recurses from the root path `""` over `listing(path)`: `.virtualFolders` recurses into each child folder, `.location(loc)` gives `SearchUpstream(folder: path, fs: loc.qualified, leaf:)`. Listing's own hop budget and cycle set decide where it stops; no separate counters. `memberUpstreams` loses its only caller and goes.

- [ ] **Step 1: Write the failing tests** (`@Suite("MemberRouter search upstreams") struct SearchUpstreamTests` in `MemberLeafTests.swift`, reusing `MemberLeafTests.entries`, `exports`, `links`, `typed`, `combine`, made non-private)

- `unroutedDomainReturnsNoSearchUpstreams`: `MemberRouter(remoteName: "unrouted", …).searchUpstreams == []`.
- `oneLocationExpandsACombineMemberIntoItsLeaves`: `#clouds` with modes `["comb": .links, "myalias": .copies]` and overrides → folders `comb/a, comb/c, comb/g, comb/gone, comb/l, comb/os3, comb/otf, comb/s, comb/sw, comb/w, myalias`; `comb/w` fs `gdrive,<links>:Work`, `comb/a` `gdrive,<links>:Base`, `myalias` `gdrive,<exports>:Base`, `comb/s` `s3:b` with no hashes, `comb/w` MD5.
- `expandsWithoutOverridesToo`: same domain without overrides → `comb/w` fs `gdrive:Work`, no `comb` upstream.
- `nestedCombineWithParametersFollowsTheDomainsMode`: `outer` (`in` → `comb,x=y:`) in links → `in/w` fs `gdrive,<links>:Work`.
- `keepsRawWhatRcloneResolves`: members `u` → `unrouted:`, `t` → unrouted alias `toComb` → `comb:`, `r` → `comb:w/Reports`, plus an alias to an all-Drive combine → `r` `gdrive:Work/Reports`, `t` `toComb:`, `u` `unrouted:` with no hashes, the all-Drive alias kept raw with MD5.
- `cyclesAndChainsStopExpanding`: `selfComb`, `selfWithDrive`, `wideSelf` (12 self-members, finishes at once), a diamond (`left/s/d` and `right/s/d` both `gdrive:`), a 12-deep chain, a chain ending in an alias, and a subpath cycle (`root = {x: "b:y"}`, `b = {y: "c:", g: "gdrive:"}`, `c = {z: "b:"}`); for each, every upstream equals what `listing(folder)` gives (`.location` with the same qualified fs).

- [ ] **Step 2: Run them to make sure they fail**

Run: app tests with `-only-testing:NimbusTests/SearchUpstreamTests`
Expected: build failure (`searchUpstreams` / `SearchUpstream` not defined).

- [ ] **Step 3: Implement `SearchUpstream`, `searchUpstreams` and `searchUpstreams(reportedBy:)` in `MemberRouter.swift`**

- [ ] **Step 4: Run the suite and `MemberLeafTests`**

Run: app tests with `-only-testing:NimbusTests/SearchUpstreamTests -only-testing:NimbusTests/MemberLeafTests`
Expected: all pass.

- [ ] **Step 5: Commit**

```bash
git add Nimbus/Shared/MemberRouter.swift Nimbus/NimbusTests/MemberLeafTests.swift
git commit -m "feat(shared): expand nested combines into their leaves for search"
```

---

### Task 3: `DomainFS.searchHits` searches the leaves

**Files:**
- Modify: `Nimbus/Shared/DomainFS.swift` (`searchHits`)
- Test: `Nimbus/NimbusTests/DomainFSTests.swift`

**Interfaces:**
- Consumes: `MemberRouter.searchUpstreams` and `searchUpstreams(reportedBy:)` (Task 2); `CombineUpstreams.search` with compound folders (Task 1).
- Produces: no new API. `searchHits` takes `router.searchUpstreams` for a routed domain and `router.searchUpstreams(reportedBy:)` for the upstreams rclone reports for an unrouted one, hands `CombineUpstreams.search` one `CombineUpstream(folder:target:)` per `SearchUpstream` (target = its `fs`), asks each fs for its leaf's `hashTypes` (none when two upstreams on one fs disagree), and sets each hit's `md5Requested` from the upstream whose `folder + "/"` is the longest prefix of the hit's path: whether MD5 was sent for that fs. Synthesized folder hits get `false`. The single-search path for a domain without upstreams is unchanged.

- [ ] **Step 1: Write the failing tests** (in `DomainFSStringTests`, next to `md5OnlyForDriveLeaves`; reuse its `entries`, `FakeDomainRclone`, `makeFile`, `stubSearch`)

```swift
@Test(arguments: [GoogleDocumentMode.links, .copies])
func oneLocationCombineMemberSearchesEachLeafWithItsMode(mode: GoogleDocumentMode) async throws {
    let entries: [String: CloudCapabilities.Entry] = [
        "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
        "s3": .init(shareLinks: false, backendType: "s3", schemaVersion: 1),
        "Work": .init(shareLinks: false, fixedTopLevel: true,
                      memberTargets: ["docs": "gdrive:Work", "pics": "s3:p"], backendType: "combine", schemaVersion: 1),
        OneLocation.domain: .init(shareLinks: false, fixedTopLevel: true,
                                  memberTargets: ["Work": "Work:"], backendType: "combine", schemaVersion: 1),
    ]
    let driveFs = mode == .links
        ? "gdrive,export_formats='webloc',formats='',import_formats='':Work"
        : "gdrive,export_formats='docx,xlsx,pptx,svg,webloc',formats='',import_formats='':Work"
    let docName = mode == .links ? "Report.webloc" : "Report.docx"
    let fake = FakeDomainRclone()
    fake.stubSearch(fs: driveFs, result: .success([Self.makeFile(path: docName, name: docName)]))
    fake.stubSearch(fs: "s3:p", result: .success([Self.makeFile(path: "Report.png", name: "Report.png")]))
    let domainFS = DomainFS(client: fake, remoteName: OneLocation.domain, entries: entries,
                            applyingOverrides: true, documentModes: GoogleDocumentModes(recorded: ["Work": mode]))

    let hits = try await domainFS.searchHits("Report") { _, _ in }
    #expect(!fake.calls.contains(.search(fs: "Work:", query: "Report")))
    #expect(fake.hashTypes[driveFs] == ["md5"])
    #expect(fake.hashTypes["s3:p"] == [])
    let byPath = Dictionary(uniqueKeysWithValues: hits.map { ($0.file.path, $0) })
    #expect(byPath["Work/docs/\(docName)"]?.md5Requested == true)
    #expect(byPath["Work/pics/Report.png"]?.md5Requested == false)

    let folderHits = try await domainFS.searchHits("docs") { _, _ in }.map(\.file).filter(\.isDir)
    #expect(folderHits.map(\.path) == ["Work/docs"])
    #expect(folderHits.map(\.name) == ["docs"])
}

@Test func aNestedMixedCombineAsksMD5OnlyFromItsDriveLeaf() async throws {   // replaces aNestedCombineWithANonDriveMemberGetsNoMD5
    let fake = FakeDomainRclone()
    _ = try await DomainFS(client: fake, remoteName: "outerMix", entries: Self.entries).searchHits("q") { _, _ in }
    #expect(!fake.calls.contains(.search(fs: "mix:", query: "q")))
    #expect(fake.hashTypes["gdrive:"] == ["md5"])
    #expect(fake.hashTypes["s3:b"] == [])
}

@Test func unroutedDomainLeavesARoutedMemberCombineToRclone() async throws {
    let fake = FakeDomainRclone()
    fake.stubCombineUpstreams(fs: "unrouted:", result: .success([CombineUpstream(folder: "x", target: "mix:")]))
    _ = try await DomainFS(client: fake, remoteName: "unrouted", entries: Self.entries).searchHits("q") { _, _ in }
    #expect(fake.calls.contains(.search(fs: "mix:", query: "q")))
    #expect(!fake.calls.contains(.search(fs: "gdrive:", query: "q")))
}
```

Also: `rawAllDriveCombineThroughAliasRequestsMD5` (a raw all-Drive combine behind an unrouted alias is searched with MD5 and its hits say so), `partialFailureInNestedCombineReportsCompoundFolderAndKeepsSiblingHits` (`onMemberFailure` gets `Work/pics`; `Work/docs` hits stay), and `sharedFsWithDisagreeingHashTypesRequestsNoHashes` (that fs is searched with `[]`, its hits have `md5Requested == false`). `ServiceDocumentPolicyTests.searchHitsCarryFalseMD5ForMixedNestedCombineSoPlainWeblocStaysWritable` reaches its mixed combine through an alias, so it still covers a combine rclone searches whole.

Update `md5OnlyForDriveLeaves`: the `n1` chain is now searched at its leaf, so replace `search.hashTypes["n1:"] == ["md5"]` (and its comment) with `search.hashTypes["gdrive:Deep"] == ["md5"]` and `search.hashTypes["n1:"] == nil`.

- [ ] **Step 2: Run them to make sure they fail**

Run: app tests with `-only-testing:NimbusTests/DomainFSTests -only-testing:NimbusTests/DomainFSStringTests`
Expected: the new and updated tests fail (rclone is asked to search `Work:`, `mix:`, `n1:`).

- [ ] **Step 3: Rework `searchHits` around `router.searchUpstreams`**

- [ ] **Step 4: Run the whole app suite and RcloneKit**

Run: the app test command from Global Constraints, then `cd RcloneKit && swift test`
Expected: everything passes except known snapshot failures.

- [ ] **Step 5: Commit**

```bash
git add Nimbus/Shared/DomainFS.swift Nimbus/NimbusTests/DomainFSTests.swift
git commit -m "fix(finder): search Drives inside nested combines with Finder's overrides"
```
