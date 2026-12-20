import Testing
import Foundation
import RcloneKit
@testable import Nimbus

/// Backend resolution through combines, the one location and aliases, and
/// where `DriveFinderFS` lands (the alias leaf rule).
@Suite("MemberRouter leaves")
struct MemberLeafTests {
    static let exports = "export_formats='docx,xlsx,pptx,svg,webloc',formats='',import_formats=''"
    static let links = "export_formats='webloc',formats='',import_formats=''"

    static func typed(_ type: String, alias: String? = nil) -> CloudCapabilities.Entry {
        .init(shareLinks: false, backendType: type, aliasTarget: alias, schemaVersion: 1)
    }

    static func combine(_ targets: [String: String]) -> CloudCapabilities.Entry {
        .init(shareLinks: false, fixedTopLevel: true, memberTargets: targets, backendType: "combine", schemaVersion: 1)
    }

    static let entries: [String: CloudCapabilities.Entry] = [
        "gdrive": typed("drive"),
        "s3": typed("s3"),
        "crypt1": typed("crypt"),
        "myalias": typed("alias", alias: "gdrive:Base"),
        "workalias": typed("alias", alias: "gdrive:Work"),
        "a2": typed("alias", alias: "myalias:Deeper"),
        "s3alias": typed("alias", alias: "s3:bucket"),
        "cryptalias": typed("alias", alias: "crypt1:"),
        "goneAlias": typed("alias", alias: "deleted:"),
        "loopA": typed("alias", alias: "loopB:"),
        "loopB": typed("alias", alias: "loopA:"),
        "combAlias": typed("alias", alias: "comb:w/Reports"),
        "comb": combine([
            "g": "gdrive:",
            "w": "gdrive:Work",
            "sw": "gdrive,shared_with_me=true:",
            "l": "/Volumes/x",
            "otf": ":drive:",
            "os3": ":s3:bkt",
            "a": "myalias:",
            "c": "crypt1:",
            "gone": "deleted:",
            "s": "s3:b",
        ]),
        "unrouted": .init(shareLinks: false, fixedTopLevel: false, backendType: "combine", schemaVersion: 1),
        "outer": combine(["in": "comb,x=y:"]),
        "#clouds": combine(["comb": "comb:", "myalias": "myalias:"]),
    ]

    private static func router(
        _ name: String,
        overrides: Bool = false,
        modes: GoogleDocumentModes = .unrecorded
    ) -> MemberRouter {
        MemberRouter(remoteName: name, entries: entries, appliesOverrides: overrides, documentModes: modes)
    }

    private static func whole(_ fs: String, _ remote: String, prefix: String = "") -> MemberRoute {
        .whole(MemberLocation(fs: fs, remote: remote, prefix: prefix))
    }

    private static func member(_ fs: String, _ remote: String, _ prefix: String) -> MemberRoute {
        .member(MemberLocation(fs: fs, remote: remote, prefix: prefix))
    }

    @Test(arguments: [
        ("gdrive", true), ("a2", true), ("combAlias", true), ("comb", true), ("outer", true), ("#clouds", true),
        ("s3", false), ("crypt1", false), ("goneAlias", false), ("loopA", false), ("unrouted", false), ("missing", false),
    ])
    func reachesDrive(_ name: String, _ expected: Bool) {
        #expect(Self.router(name).reachesDrive() == expected)
    }

    @Test func aDriveBehindAUnionOrAnAliasOfAWholeCombineIsNotReached() {
        let entries = Self.entries.merging([
            "union": Self.typed("union"), "combined": Self.combine(["u": "union:", "s": "s3:"]),
            "wholeAlias": Self.typed("alias", alias: "comb:"),
        ]) { $1 }
        for name in ["union", "combined", "wholeAlias"] {
            #expect(!MemberRouter(remoteName: name, entries: entries).reachesDrive())
        }
    }

    // MARK: Export only

    private static func exportOnlyRouter(_ name: String) -> MemberRouter {
        MemberRouter(remoteName: name, entries: entries, exportOnly: "pdf")
    }

    private static func location(_ route: MemberRoute) -> MemberLocation? {
        switch route {
        case .whole(let location), .member(let location): location
        default: nil
        }
    }

    @Test(arguments: [
        ("comb", "w/x", "Work"),
        ("myalias", "x", "Base"),
        ("gdrive", "x", ""),
        ("#clouds", "comb/a/x", "Base"),
    ])
    func exportOnlyThroughCombineAndAlias(name: String, path: String, subpath: String) throws {
        let location = try #require(Self.location(Self.exportOnlyRouter(name).routing(path).route))
        let fs = try RcloneConnectionString(parsing: location.fs)
        #expect(fs.remoteName == "gdrive")
        #expect(fs.subpath == subpath)
        #expect(fs.params["export_formats"] == "pdf")
        #expect(fs.params["formats"] == "")
        #expect(location.remote == "x")
    }

    @Test func exportOnlyLeavesOtherBackendsAlone() throws {
        // A non-Drive leaf gets no parameters.
        let s3 = try #require(Self.location(Self.exportOnlyRouter("s3").routing("x").route))
        #expect(try RcloneConnectionString(parsing: s3.fs).params.isEmpty)
        let combS3 = try #require(Self.location(Self.exportOnlyRouter("comb").routing("s/x").route))
        #expect(try RcloneConnectionString(parsing: combS3.fs).params.isEmpty)
    }

    @Test func configuredFormatsForNonDriveIsEmpty() {
        #expect(Self.router("s3").configuredExportFormats("x").isEmpty)
        #expect(Self.router("comb").configuredExportFormats("s/x").isEmpty)
        #expect(Self.router("comb").configuredExportFormats("l/x").isEmpty)
    }

    @Test func configuredFormatsComeFromTheDriveLeaf() {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, backendType: "drive", exportFormats: "docx, .pdf", schemaVersion: 1),
            "al": Self.typed("alias", alias: "gdrive:Base"),
        ]
        // Not changed by the override that replaces the leaf's own list.
        for router in [
            MemberRouter(remoteName: "al", entries: entries),
            MemberRouter(remoteName: "al", entries: entries, exportOnly: "webloc"),
        ] {
            #expect(router.configuredExportFormats("x") == ["docx", "pdf"])
        }
    }

    // MARK: Leaves

    @Test(arguments: [
        ("gdrive", "x", "drive", "gdrive"),
        ("myalias", "x", "drive", "gdrive"),
        ("a2", "x", "drive", "gdrive"),
        ("s3alias", "x", "s3", "s3"),
        ("cryptalias", "x", "crypt", "crypt1"),
        ("comb", "g/x", "drive", "gdrive"),
        ("comb", "w/x", "drive", "gdrive"),
        ("comb", "sw/x", "drive", "gdrive,shared_with_me='true'"),
        ("comb", "l/x", "local", ":local"),
        ("comb", "otf/x", "drive", ":drive"),
        ("comb", "os3/x", "s3", ":s3"),
        ("comb", "a/x", "drive", "gdrive"),
        ("comb", "c/x", "crypt", "crypt1"),
        ("#clouds", "comb/a/x", "drive", "gdrive"),
        ("#clouds", "myalias/x", "drive", "gdrive"),
        ("combAlias", "x", "drive", "gdrive"),
    ] as [(String, String, String, String)])
    func resolvesTheLeaf(remote: String, path: String, type: String, identity: String) {
        let router = Self.router(remote)
        #expect(router.routing(path).leaf == MemberLeaf(backendType: type, identity: identity))
    }

    @Test func unresolvedLeaves() {
        // A deleted member, an alias to a deleted remote, a cycle.
        #expect(Self.router("comb").routing("gone/x").leaf == .unresolved)
        #expect(Self.router("goneAlias").routing("x").leaf == .unresolved)
        #expect(Self.router("loopA").routing("x").leaf == .unresolved)
        // An unrouted combine, and a routed one's own folders.
        #expect(Self.router("unrouted").routing("x/y").leaf == .combine)
        #expect(Self.router("comb").routing("g").leaf == .combine)
        #expect(Self.router("comb").routing("").leaf == .combine)
        #expect(Self.router("comb").routing("nope/x").leaf == .unresolved)
    }

    @Test func aliasesOverOneDriveShareTheirIdentity() {
        #expect(Self.router("myalias").routing("x").leaf == Self.router("workalias").routing("y").leaf)
        #expect(Self.router("comb").routing("sw/x").leaf != Self.router("comb").routing("g/x").leaf)
    }

    @Test func listingATopLevelDriveFolderIsDrive() {
        #expect(Self.router("comb").listing("g").leaf.backendType == "drive")
        #expect(Self.router("comb").listing("").leaf.backendType == "combine")
        #expect(Self.router("#clouds").listing("myalias").leaf.backendType == "drive")
    }

    @Test func resolveLeafTargetFollowsAliasesAndCombineSubpaths() {
        let router = Self.router("comb")
        #expect(router.resolveLeafTarget("myalias:", location: "comb") == ("myalias:", MemberLeaf(backendType: "drive", identity: "gdrive")))
        #expect(router.resolveLeafTarget("s3:b", location: "comb").leaf.backendType == "s3")
        #expect(router.resolveLeafTarget("comb:", location: "comb") == ("comb:", .combine))
        #expect(router.resolveLeafTarget("combAlias:", location: "comb").fs == "combAlias:")
        #expect(router.resolveLeafTarget("combAlias:", location: "comb").leaf.backendType == "drive")
        let on = Self.router("comb", overrides: true)
        #expect(on.resolveLeafTarget("myalias:", location: "comb").fs == "gdrive,\(Self.exports):Base")
        #expect(on.resolveLeafTarget("combAlias:", location: "comb").fs == "gdrive,\(Self.exports):Work/Reports")
        #expect(on.resolveLeafTarget("comb:", location: "comb") == ("comb:", .combine))
    }

    // MARK: Google document modes

    @Test func linksForAPlainDrive() {
        let linksModes = GoogleDocumentModes(recorded: ["gdrive": .links])
        #expect(Self.router("gdrive", overrides: true, modes: linksModes).routing("a/b").route
                == Self.whole("gdrive,\(Self.links):", "a/b"))

        let copiesModes = GoogleDocumentModes(recorded: ["gdrive": .copies])
        #expect(Self.router("gdrive", overrides: true, modes: copiesModes).routing("a/b").route
                == Self.whole("gdrive,\(Self.exports):", "a/b"))

        #expect(Self.router("gdrive", overrides: true, modes: .unrecorded).routing("a/b").route
                == Self.whole("gdrive,\(Self.exports):", "a/b"))
    }

    @Test func linksForAnAlias() {
        let aliasLinks = GoogleDocumentModes(recorded: ["myalias": .links])
        #expect(Self.router("myalias", overrides: true, modes: aliasLinks).routing("x").route
                == Self.whole("gdrive,\(Self.links):Base", "x"))

        // The location decides, not the underlying Drive it reaches.
        let aliasCopies = GoogleDocumentModes(recorded: ["gdrive": .links, "myalias": .copies])
        #expect(Self.router("myalias", overrides: true, modes: aliasCopies).routing("x").route
                == Self.whole("gdrive,\(Self.exports):Base", "x"))
    }

    @Test func linksTouchOnlyDriveMembers() {
        let modes = GoogleDocumentModes(recorded: ["comb": .links])
        let router = Self.router("comb", overrides: true, modes: modes)
        #expect(router.routing("w/x").route == Self.member("gdrive,\(Self.links):Work", "x", "w"))
        #expect(router.routing("s/x").route == Self.member("s3:b", "x", "s"))
        #expect(router.routing("c/x").route == Self.member("crypt1:", "x", "c"))
    }

    @Test func oneLocationMembersFollowTheirOwnMode() {
        let modes = GoogleDocumentModes(recorded: ["myalias": .links, "comb": .copies])
        let router = Self.router("#clouds", overrides: true, modes: modes)
        #expect(router.routing("myalias/x").route == Self.member("gdrive,\(Self.links):Base", "x", "myalias"))
        #expect(router.routing("comb/w/x").route == Self.member("gdrive,\(Self.exports):Work", "x", "comb/w"))
        #expect(router.routing("").route == .root)
        #expect(router.routing("myalias").route == .topLevel(folder: "myalias"))
        #expect(router.location(ofDomainPath: "myalias/x") == "myalias")
        #expect(router.location(ofDomainPath: "") == "")
    }

    @Test func overridesOffIgnoreModes() {
        let modes = GoogleDocumentModes(recorded: ["gdrive": .links])
        #expect(Self.router("gdrive", overrides: false, modes: modes).routing("a/b").route
                == Self.whole("gdrive:", "a/b"))
    }

    @Test func searchAndShareHopFollowTheLocation() {
        let modes = GoogleDocumentModes(recorded: ["comb": .links])
        let router = Self.router("comb", overrides: true, modes: modes)
        #expect(router.resolveLeafTarget("myalias:", location: "comb").fs == "gdrive,\(Self.links):Base")
        // Absent from a recorded file defaults to links.
        #expect(router.resolveLeafTarget("myalias:", location: "other").fs == "gdrive,\(Self.links):Base")

        let unrecorded = Self.router("comb", overrides: true, modes: .unrecorded)
        #expect(unrecorded.resolveLeafTarget("myalias:", location: "comb").fs == "gdrive,\(Self.exports):Base")
    }

    @Test func linksThroughAliasToCombineAndNestedCombine() {
        let aliasModes = GoogleDocumentModes(recorded: ["combAlias": .links])
        #expect(Self.router("combAlias", overrides: true, modes: aliasModes).routing("x").route
                == Self.whole("gdrive,\(Self.links):Work/Reports", "x"))

        let nestedModes = GoogleDocumentModes(recorded: ["outer": .links])
        #expect(Self.router("outer", overrides: true, modes: nestedModes).routing("in/w/x").route
                == Self.member("gdrive,\(Self.links):Work", "x", "in/w"))
    }

    @Test func oneLocationSubfolderListingFollowsItsMembersMode() {
        let modes = GoogleDocumentModes(recorded: ["myalias": .links, "comb": .copies])
        let router = Self.router("#clouds", overrides: true, modes: modes)
        #expect(router.listing("myalias/sub").target
                == .location(MemberLocation(fs: "gdrive,\(Self.links):Base", remote: "sub", prefix: "myalias")))
        #expect(router.listing("comb/w/sub").target
                == .location(MemberLocation(fs: "gdrive,\(Self.exports):Work", remote: "sub", prefix: "comb/w")))

        let reversed = GoogleDocumentModes(recorded: ["myalias": .copies, "comb": .links])
        let reversedRouter = Self.router("#clouds", overrides: true, modes: reversed)
        #expect(reversedRouter.listing("myalias/sub").target
                == .location(MemberLocation(fs: "gdrive,\(Self.exports):Base", remote: "sub", prefix: "myalias")))
        #expect(reversedRouter.listing("comb/w/sub").target
                == .location(MemberLocation(fs: "gdrive,\(Self.links):Work", remote: "sub", prefix: "comb/w")))
    }

    // MARK: Locations

    @Test func overridesOffKeepTodaysStrings() {
        #expect(Self.router("myalias").routing("x").route == Self.whole("myalias:", "x"))
        #expect(Self.router("a2").routing("x").route == Self.whole("a2:", "x"))
        #expect(Self.router("combAlias").routing("x").route == Self.whole("combAlias:", "x"))
        #expect(Self.router("comb").routing("a/x").route == Self.member("myalias:", "x", "a"))
        #expect(Self.router("comb").routing("c/x").route == Self.member("crypt1:", "x", "c"))
        #expect(Self.router("comb").routing("otf/x").route == Self.member(":drive:", "x", "otf"))
        #expect(Self.router("#clouds").routing("comb/a/x").route == Self.member("myalias:", "x", "comb/a"))
    }

    @Test func aliasLeafRuleAppliesOverridesToTheLeaf() {
        #expect(Self.router("myalias", overrides: true).routing("x").route
                == Self.whole("gdrive,\(Self.exports):Base", "x"))
        #expect(Self.router("a2", overrides: true).routing("x").route
                == Self.whole("gdrive,\(Self.exports):Base/Deeper", "x"))
        #expect(Self.router("comb", overrides: true).routing("a/x").route
                == Self.member("gdrive,\(Self.exports):Base", "x", "a"))
        #expect(Self.router("#clouds", overrides: true).routing("comb/a/x").route
                == Self.member("gdrive,\(Self.exports):Base", "x", "comb/a"))
        // alias -> comb:sub -> Drive member: the member's leaf.
        #expect(Self.router("combAlias", overrides: true).routing("x").route
                == Self.whole("gdrive,\(Self.exports):Work/Reports", "x"))
        #expect(Self.router("comb", overrides: true).routing("otf/x").route
                == Self.member(":drive,\(Self.exports):", "x", "otf"))
    }

    @Test func overridesLeaveOtherBackendsAlone() {
        #expect(Self.router("s3alias", overrides: true).routing("x").route == Self.whole("s3alias:", "x"))
        #expect(Self.router("cryptalias", overrides: true).routing("x").route == Self.whole("cryptalias:", "x"))
        #expect(Self.router("comb", overrides: true).routing("c/x").route == Self.member("crypt1:", "x", "c"))
        #expect(Self.router("comb", overrides: true).routing("l/x").route == Self.member("/Volumes/x", "x", "l"))
        #expect(Self.router("goneAlias", overrides: true).routing("x").route == Self.whole("goneAlias:", "x"))
    }

    @Test func forcesTrashTable() {
        let comb = Self.router("comb")
        #expect(comb.routing("w/x", forcesTrash: true).route == Self.member("gdrive,use_trash='true':Work", "x", "w"))
        #expect(comb.routing("sw/x", forcesTrash: true).route
                == Self.member("gdrive,shared_with_me='true',use_trash='true':", "x", "sw"))
        #expect(comb.routing("s/x", forcesTrash: true).route == Self.member("s3:b", "x", "s"))
        #expect(Self.router("myalias").routing("x", forcesTrash: true).route == Self.whole("gdrive,use_trash='true':Base", "x"))
        #expect(Self.router("s3alias").routing("x", forcesTrash: true).route == Self.whole("s3alias:", "x"))
    }

    @Test func aliasOverCombineRootDoesNotBecomeRouted() throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "rootAlias": Self.typed("alias", alias: "comb:"),
            "comb": Self.combine(["g": "gdrive:"]),
            "gdrive": Self.typed("drive"),
        ]
        let router = MemberRouter(remoteName: "rootAlias", entries: entries)
        #expect(!router.isRouted)
        #expect(router.routing("g/x").route == Self.whole("rootAlias:", "g/x"))
        #expect(router.routing("g/x").leaf.backendType == "drive")
        #expect(router.routing("g").leaf == .combine)
        let on = MemberRouter(remoteName: "rootAlias", entries: entries, appliesOverrides: true)
        #expect(on.routing("g").route == Self.whole("rootAlias:", "g"))
        #expect(on.routing("g", forcesTrash: true).route == Self.whole("rootAlias:", "g"))
        // Inside the folder the alias leaf rule applies, as for any alias.
        #expect(on.routing("g/x").route == Self.whole("gdrive,\(Self.exports):", "x", prefix: "g"))
        let fs = DomainFS(client: NoopDomainRclone(), remoteName: "rootAlias", entries: entries)
        #expect(try fs.refusesWrite(at: "g") == nil)
    }

    @Test func memberTargetWithParamsIsFollowedAsOnMain() {
        let router = Self.router("outer")
        #expect(router.routing("in/w/x").route == Self.member("gdrive:Work", "x", "in/w"))
        #expect(router.listing("in").target == .virtualFolders(prefix: "in", folders: Self.entries["comb"]!.memberTargets!.keys.sorted()))
    }

    /// Depths 1-4 route as they did with `maxHops` 4.
    @Test func shallowChainsRouteAsBefore() {
        var entries: [String: CloudCapabilities.Entry] = [:]
        for level in 1...4 {
            entries["c\(level)"] = Self.combine(["f\(level)": level == 4 ? "gdrive:Leaf" : "c\(level + 1):"])
        }
        let router = MemberRouter(remoteName: "c1", entries: entries)
        #expect(router.routing("f1/f2/f3/f4/x").route == Self.member("gdrive:Leaf", "x", "f1/f2/f3/f4"))
        #expect(router.routing("f1/f2/f3").route == .topLevel(folder: "f1/f2/f3"))
    }

    @Test func selfReferencingCombineAndDiamondLeaves() {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": Self.typed("drive"),
            "myalias": Self.typed("alias", alias: "gdrive:Base"),
            "selfComb": Self.combine(["a": "selfComb:", "b": "selfComb:"]),
            "selfWithDrive": Self.combine(["a": "selfWithDrive:", "g": "gdrive:"]),
            "wideSelf": Self.combine(Dictionary(uniqueKeysWithValues: (0..<12).map { ("m\($0)", "wideSelf:") })),
            "combAliasLoop": Self.combine(["a": "backToComb:"]),
            "backToComb": Self.typed("alias", alias: "combAliasLoop:"),
            "diamond": Self.combine(["left": "midA:", "right": "midB:"]),
            "midA": Self.combine(["s": "shared:"]),
            "midB": Self.combine(["s": "shared:"]),
            "shared": Self.combine(["d": "gdrive:"]),
            "aliasDiamond": Self.combine(["a": "myalias:", "b": "myalias:"]),
        ]
        for cyclic in ["selfComb", "selfWithDrive", "wideSelf", "combAliasLoop"] {
            let router = MemberRouter(remoteName: cyclic, entries: entries)
            #expect(router.routing("").leaf == .combine, "\(cyclic)")
            #expect(router.listing("").leaf == .combine, "\(cyclic)")
            #expect(router.resolveLeafTarget("\(cyclic):", location: cyclic).leaf == .combine, "\(cyclic)")
        }

        let md5Combine = MemberLeaf(backendType: "combine", identity: nil, hashTypes: MemberLeaf.md5)
        let diamond = MemberRouter(remoteName: "diamond", entries: entries)
        #expect(diamond.routing("").leaf == md5Combine)
        #expect(diamond.listing("").leaf == md5Combine)
        #expect(diamond.resolveLeafTarget("diamond:", location: "diamond").leaf == md5Combine)
        #expect(diamond.routing("left/s/d/x").leaf == MemberLeaf(backendType: "drive", identity: "gdrive"))
        #expect(diamond.routing("right/s/d/x").leaf == MemberLeaf(backendType: "drive", identity: "gdrive"))

        let aliasDiamond = MemberRouter(remoteName: "aliasDiamond", entries: entries)
        #expect(aliasDiamond.routing("").leaf == md5Combine)
    }

    @Test func emptyAliasTargetIsUnresolvedNotLocal() {
        let entries: [String: CloudCapabilities.Entry] = [
            "emptyAlias": Self.typed("alias", alias: ""),
            "toEmptySub": Self.typed("alias", alias: "emptyAlias:sub"),
            "comb": Self.combine(["e": "emptyAlias:sub", "r": "emptyAlias:"]),
        ]
        #expect(MemberRouter(remoteName: "emptyAlias", entries: entries).routing("x").leaf == .unresolved)
        #expect(MemberRouter(remoteName: "toEmptySub", entries: entries).routing("x").leaf == .unresolved)
        let comb = MemberRouter(remoteName: "comb", entries: entries)
        #expect(comb.routing("e/x").leaf == .unresolved)
        #expect(comb.routing("r/x").leaf == .unresolved)
        #expect(comb.resolveLeafTarget("emptyAlias:sub", location: "comb").leaf == .unresolved)
    }
}

@Suite("MemberRouter search upstreams")
struct SearchUpstreamTests {
    typealias E = MemberLeafTests

    private static func assertListingParity(
        _ router: MemberRouter,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let upstreams = router.searchUpstreams
        for upstream in upstreams {
            let listed = router.listing(upstream.folder)
            if case .location(let loc) = listed.target {
                #expect(loc.qualified == upstream.fs, sourceLocation: sourceLocation)
                #expect(listed.leaf == upstream.leaf, sourceLocation: sourceLocation)
            } else {
                Issue.record(
                    "expected .location for \(upstream.folder), got \(listed.target)",
                    sourceLocation: sourceLocation
                )
            }
        }
    }

    @Test func unroutedDomainReturnsNoSearchUpstreams() {
        #expect(MemberRouter(remoteName: "gdrive", entries: E.entries).searchUpstreams.isEmpty)
        #expect(MemberRouter(remoteName: "unrouted", entries: E.entries).searchUpstreams.isEmpty)
    }

    @Test func oneLocationExpandsACombineMemberIntoItsLeaves() {
        let router = MemberRouter(
            remoteName: OneLocation.domain, entries: E.entries, appliesOverrides: true,
            documentModes: GoogleDocumentModes(recorded: ["comb": .links, "myalias": .copies])
        )
        let expanded = router.searchUpstreams
        #expect(expanded.map(\.folder) == [
            "comb/a", "comb/c", "comb/g", "comb/gone", "comb/l", "comb/os3",
            "comb/otf", "comb/s", "comb/sw", "comb/w", "myalias",
        ])
        let byFolder = Dictionary(uniqueKeysWithValues: expanded.map { ($0.folder, $0) })
        #expect(byFolder["comb/w"]?.fs == "gdrive,\(E.links):Work")
        #expect(byFolder["comb/a"]?.fs == "gdrive,\(E.links):Base")
        #expect(byFolder["myalias"]?.fs == "gdrive,\(E.exports):Base")
        #expect(byFolder["comb/s"]?.fs == "s3:b")
        #expect(byFolder["comb/s"]?.leaf.hashTypes == [])
        #expect(byFolder["comb/w"]?.leaf.hashTypes == MemberLeaf.md5)
    }

    @Test func expandsWithoutOverridesToo() {
        let router = MemberRouter(remoteName: OneLocation.domain, entries: E.entries)
        let byFolder = Dictionary(uniqueKeysWithValues: router.searchUpstreams.map { ($0.folder, $0) })
        #expect(byFolder["comb/w"]?.fs == "gdrive:Work")
        #expect(byFolder["comb"] == nil)
    }

    @Test func nestedCombineWithParametersFollowsTheDomainsMode() {
        let router = MemberRouter(
            remoteName: "outer", entries: E.entries, appliesOverrides: true,
            documentModes: GoogleDocumentModes(recorded: ["outer": .links])
        )
        let byFolder = Dictionary(uniqueKeysWithValues: router.searchUpstreams.map { ($0.folder, $0) })
        #expect(byFolder["in/w"]?.fs == "gdrive,\(E.links):Work")
        #expect(byFolder["in"] == nil)
    }

    @Test func keepsRawWhatRcloneResolves() {
        var entries = E.entries
        entries["n1"] = E.combine(["m": "n2:"])
        entries["n2"] = E.combine(["m": "gdrive:Deep"])
        entries["toDeep"] = E.typed("alias", alias: "n1:")
        entries["toComb"] = E.typed("alias", alias: "comb:")
        entries["host"] = E.combine([
            "u": "unrouted:", "t": "toComb:", "d": "toDeep:", "r": "comb:w/Reports",
        ])
        let router = MemberRouter(remoteName: "host", entries: entries)
        let upstreams = router.searchUpstreams
        #expect(upstreams.map { [$0.folder, $0.fs] } == [
            ["d", "toDeep:"], ["r", "gdrive:Work/Reports"], ["t", "toComb:"], ["u", "unrouted:"],
        ])
        let byFolder = Dictionary(uniqueKeysWithValues: upstreams.map { ($0.folder, $0) })
        #expect(byFolder["u"]?.leaf.hashTypes == [])
        #expect(byFolder["t"]?.leaf.hashTypes == [])
        #expect(byFolder["d"]?.leaf.hashTypes == MemberLeaf.md5)
        #expect(byFolder["r"]?.leaf.hashTypes == MemberLeaf.md5)
    }

    @Test func cyclesAndChainsStopExpanding() {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": E.typed("drive"),
            "selfComb": E.combine(["a": "selfComb:", "b": "selfComb:"]),
            "selfWithDrive": E.combine(["a": "selfWithDrive:", "g": "gdrive:"]),
            "wideSelf": E.combine(Dictionary(uniqueKeysWithValues: (0..<12).map { ("m\($0)", "wideSelf:") })),
            "diamond": E.combine(["left": "midA:", "right": "midB:"]),
            "midA": E.combine(["s": "shared:"]),
            "midB": E.combine(["s": "shared:"]),
            "shared": E.combine(["d": "gdrive:"]),
        ]
        let self1 = MemberRouter(remoteName: "selfComb", entries: entries)
        #expect(self1.searchUpstreams.map { [$0.folder, $0.fs] } == [["a", "selfComb:"], ["b", "selfComb:"]])
        Self.assertListingParity(self1)
        let mixed = MemberRouter(remoteName: "selfWithDrive", entries: entries)
        #expect(mixed.searchUpstreams.map { [$0.folder, $0.fs] } == [["a", "selfWithDrive:"], ["g", "gdrive:"]])
        Self.assertListingParity(mixed)
        let wide = MemberRouter(remoteName: "wideSelf", entries: entries)
        #expect(wide.searchUpstreams.count == 12)
        Self.assertListingParity(wide)
        let diamond = MemberRouter(remoteName: "diamond", entries: entries)
        #expect(diamond.searchUpstreams.map { [$0.folder, $0.fs] } == [["left/s/d", "gdrive:"], ["right/s/d", "gdrive:"]])
        Self.assertListingParity(diamond)

        // c0 → c1 → … → c11 → gdrive: stops at the exact depth listing stops.
        var chain: [String: CloudCapabilities.Entry] = ["gdrive": E.typed("drive")]
        for i in 0..<12 {
            chain["c\(i)"] = E.combine(["m": i == 11 ? "gdrive:" : "c\(i + 1):"])
        }
        let deep = MemberRouter(
            remoteName: "c0", entries: chain, appliesOverrides: true,
            documentModes: GoogleDocumentModes(recorded: ["c0": .links])
        )
        let stopped = deep.searchUpstreams
        let stopFolder = Array(repeating: "m", count: MemberRouter.maxHops).joined(separator: "/")
        let parentFolder = Array(repeating: "m", count: MemberRouter.maxHops - 1).joined(separator: "/")
        #expect(stopped == [SearchUpstream(folder: stopFolder, fs: "c\(MemberRouter.maxHops):", leaf: .unresolved)])
        #expect(deep.listing(parentFolder).target == .virtualFolders(prefix: parentFolder, folders: ["m"]))
        Self.assertListingParity(deep)

        // Subpath cycle: root = {x: "b:y"}, b = {y: "c:", g: "gdrive:"}, c = {z: "b:"}.
        let subpathEntries: [String: CloudCapabilities.Entry] = [
            "gdrive": E.typed("drive"),
            "root": E.combine(["x": "b:y"]),
            "b": E.combine(["y": "c:", "g": "gdrive:"]),
            "c": E.combine(["z": "b:"]),
        ]
        let subpathCycle = MemberRouter(
            remoteName: "root", entries: subpathEntries, appliesOverrides: true,
            documentModes: GoogleDocumentModes(recorded: ["root": .links])
        )
        let subpathUpstreams = subpathCycle.searchUpstreams
        #expect(subpathUpstreams == [SearchUpstream(folder: "x/z", fs: "b:", leaf: .unresolved)])
        Self.assertListingParity(subpathCycle)

        // Chain ending in an alias: c0 → … → c7 → myalias: stops raw at myalias:, matching listing.
        var aliasChainEntries: [String: CloudCapabilities.Entry] = [
            "gdrive": E.typed("drive"),
            "myalias": E.typed("alias", alias: "gdrive:Base"),
        ]
        for i in 0..<MemberRouter.maxHops {
            aliasChainEntries["c\(i)"] = E.combine([
                "m": i == MemberRouter.maxHops - 1 ? "myalias:" : "c\(i + 1):",
            ])
        }
        let aliasChain = MemberRouter(
            remoteName: "c0", entries: aliasChainEntries, appliesOverrides: true,
            documentModes: GoogleDocumentModes(recorded: ["c0": .links])
        )
        let aliasStopped = aliasChain.searchUpstreams
        #expect(aliasStopped == [SearchUpstream(folder: stopFolder, fs: "myalias:", leaf: .unresolved)])
        Self.assertListingParity(aliasChain)
    }
}

@Suite("MemberLeaf link exports")
struct MemberLeafLinkExportTests {
    private static func file(mime: String, size: Int64, md5: String? = nil) -> FileItem {
        FileItem(path: "x", name: "x", size: size, mimeType: mime, modTime: nil, isDir: false,
                 fileID: nil, qualifiedRemotePath: "x", hashes: md5.map { ["md5": $0] })
    }

    private let drive = MemberLeaf(backendType: "drive", identity: "gdrive")

    @Test func aFormIsALinkExport() {
        #expect(drive.isLinkExport(Self.file(mime: "application/x-link-webloc", size: 120)))
    }

    @Test func aPlainUploadedWeblocWithAnMD5IsNot() {
        #expect(!drive.isLinkExport(Self.file(mime: "application/x-link-webloc", size: 120, md5: "abc")))
    }

    @Test func aContentExportIsADocumentButNotALink() {
        let document = Self.file(mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", size: -1)
        #expect(drive.isServiceDocument(document))
        #expect(!drive.isLinkExport(document))
    }

    @Test func aLinkMimeTypeOnAnotherBackendIsNot() {
        let s3 = MemberLeaf(backendType: "s3", identity: "s3")
        #expect(!s3.isLinkExport(Self.file(mime: "application/x-link-webloc", size: 120)))
    }
}

/// A client that answers nothing, for tests that never reach rclone.
struct NoopDomainRclone: DomainRclone {
    func listFiles(fs: String, remote: String, recurse: Bool, filesOnly: Bool, hashTypes: [String], timeout: TimeInterval?) async throws -> [FileItem] { [] }
    func item(fs: String, remote: String, hashTypes: [String]) async throws -> FileItem? { nil }
    func search(fs: String, query: String, hashTypes: [String]) async throws -> [FileItem] { [] }
    func combineUpstreams(fs: String) async throws -> [CombineUpstream]? { nil }
    func publicLinkLocation(fs: String, remote: String) async throws -> (fs: String, remote: String) { (fs, remote) }
}
