import FileProvider
import Foundation
import RcloneKit
import Testing
import os
@testable import Nimbus

@Suite("ServiceDocumentPolicy & ServiceDocumentItemState")
struct ServiceDocumentPolicyTests {
    private static func makeFile(
        path: String = "Doc.docx",
        name: String? = nil,
        size: Int64 = -1,
        mimeType: String = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        isDir: Bool = false,
        fileID: String? = "1AbC_23-xyZ",
        hashes: [String: String]? = nil
    ) -> FileItem {
        let resolvedName = name ?? (path as NSString).lastPathComponent
        return FileItem(
            path: path,
            name: resolvedName,
            size: size,
            mimeType: mimeType,
            modTime: Date(timeIntervalSince1970: 1_700_000_000),
            isDir: isDir,
            fileID: fileID,
            qualifiedRemotePath: "gdrive:\(path)",
            hashes: hashes
        )
    }

    // MARK: - normalizedMimeType & isLinkMimeType

    @Test func normalizedMimeTypeStripsParamsTrimsAndLowercases() {
        #expect(ServiceDocumentPolicy.normalizedMimeType("TEXT/CSV; charset=utf-8") == "text/csv")
        #expect(ServiceDocumentPolicy.normalizedMimeType("  Application/X-Link-Webloc ; foo=bar ") == "application/x-link-webloc")
        #expect(ServiceDocumentPolicy.normalizedMimeType("application/pdf") == "application/pdf")
        #expect(ServiceDocumentPolicy.normalizedMimeType("") == "")
        #expect(ServiceDocumentPolicy.isLinkMimeType("APPLICATION/X-LINK-HTML; charset=utf-8"))
        #expect(ServiceDocumentPolicy.isLinkMimeType("application/x-link-webloc"))
        #expect(!ServiceDocumentPolicy.isLinkMimeType("text/html"))
    }

    // MARK: - isServiceDocument

    @Test func driveClassificationRules() {
        // Negative size on Drive is always a service document (even if md5Requested is false).
        #expect(ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: -1,
            mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            hashes: nil, md5Requested: true, backendType: "drive"
        ))
        #expect(ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: -1,
            mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            hashes: nil, md5Requested: false, backendType: "drive"
        ))

        // Link MIME without MD5: service document iff md5Requested is true.
        #expect(ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: 214,
            mimeType: "application/x-link-webloc",
            hashes: nil, md5Requested: true, backendType: "drive"
        ))
        #expect(ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: 214,
            mimeType: "application/x-link-webloc",
            hashes: ["md5": ""], md5Requested: true, backendType: "drive"
        ))
        // Nested-combine hit where MD5 wasn't requested: stays ordinary.
        #expect(!ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: 214,
            mimeType: "application/x-link-webloc",
            hashes: nil, md5Requested: false, backendType: "drive"
        ))

        // Plain uploaded .webloc with MD5 stays writable / ordinary.
        #expect(!ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: 214,
            mimeType: "application/x-link-webloc",
            hashes: ["md5": "d41d8cd98f00b204e9800998ecf8427e"], md5Requested: true, backendType: "drive"
        ))
        #expect(!ServiceDocumentPolicy.isServiceDocument(
            isDir: false, size: 214,
            mimeType: "application/x-link-webloc",
            hashes: ["MD5": "d41d8cd98f00b204e9800998ecf8427e"], md5Requested: true, backendType: "drive"
        ))
    }

    @Test func dropboxAndUnresolvedClassifyNegativeSizeOnly() {
        for backend in ["dropbox", nil, "combine"] as [String?] {
            #expect(ServiceDocumentPolicy.canHoldServiceDocuments(backendType: backend))
            #expect(ServiceDocumentPolicy.isServiceDocument(
                isDir: false, size: -1, mimeType: "", hashes: nil, md5Requested: false, backendType: backend
            ))
            #expect(!ServiceDocumentPolicy.isServiceDocument(
                isDir: false, size: 120, mimeType: "application/x-link-webloc", hashes: nil, md5Requested: true, backendType: backend
            ))
        }
    }

    @Test func otherBackendsAndFoldersAreNeverServiceDocuments() {
        for backend in ["local", "s3", "google cloud storage", "google photos", "http", "crypt", "sftp", "b2", "onedrive"] {
            #expect(!ServiceDocumentPolicy.canHoldServiceDocuments(backendType: backend))
            #expect(!ServiceDocumentPolicy.isServiceDocument(
                isDir: false, size: -1, mimeType: "application/x-link-webloc", hashes: nil, md5Requested: true, backendType: backend
            ))
        }
        // Folders are never service documents, even with size -1 on Drive.
        #expect(!ServiceDocumentPolicy.isServiceDocument(
            isDir: true, size: -1, mimeType: "inode/directory", hashes: nil, md5Requested: true, backendType: "drive"
        ))
        #expect(!ServiceDocumentPolicy.isServiceDocument(
            isDir: true, size: -1, mimeType: "application/x-link-webloc", hashes: nil, md5Requested: true, backendType: "drive"
        ))
    }

    // MARK: - FileItem vs SyncedItemRecord parity & format-4 snapshots

    @Test func fileItemAndSyncedItemRecordStatesAreIdentical() {
        let cases: [(label: String, file: FileItem, backend: String?, md5Requested: Bool, expectServiceDoc: Bool)] = [
            (
                "Drive -1 export",
                Self.makeFile(path: "Spec.docx", size: -1,
                              mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                              fileID: "doc123", hashes: nil),
                "drive", true, true
            ),
            (
                "Drive positive-size link export (no MD5)",
                Self.makeFile(path: "Form.webloc", size: 220,
                              mimeType: "application/x-link-webloc",
                              fileID: "form456", hashes: nil),
                "drive", true, true
            ),
            (
                "Unresolved -1",
                Self.makeFile(path: "Unknown.docx", size: -1,
                              mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                              fileID: "doc123", hashes: nil),
                nil, false, true
            ),
            (
                "Plain .webloc with MD5",
                Self.makeFile(path: "Bookmark.webloc", size: 220,
                              mimeType: "application/x-link-webloc",
                              fileID: "plain789", hashes: ["md5": "0123456789abcdef"]),
                "drive", true, false
            ),
        ]

        for c in cases {
            let fromFile = ServiceDocumentItemState(file: c.file, backendType: c.backend, md5Requested: c.md5Requested)
            #expect(fromFile.isServiceDocument == c.expectServiceDoc, "\(c.label)")
            let fields = fromFile.recordFields(from: c.file)
            if !c.expectServiceDoc {
                // Ordinary files (including plain .webloc) never persist mimeType or fileID.
                #expect(fields.mimeType == nil, "\(c.label)")
                #expect(fields.fileID == nil, "\(c.label)")
            }
            let record = SyncedItemRecord(
                identifier: "gdrive:\(c.file.path)",
                name: c.file.name,
                isDir: c.file.isDir,
                size: c.file.size,
                modTime: c.file.modTime?.timeIntervalSince1970,
                keepState: 0,
                canShare: nil,
                mimeType: fields.mimeType,
                fileID: fields.fileID
            )
            let fromRecord = ServiceDocumentItemState(record: record, backendType: c.backend)

            #expect(fromFile == fromRecord, "\(c.label)")
            #expect(fromFile.fileCapabilities == fromRecord.fileCapabilities, "\(c.label)")
            #expect(fromFile.fileSystemFlags == fromRecord.fileSystemFlags, "\(c.label)")
            #expect(fromFile.metadataSuffix == fromRecord.metadataSuffix, "\(c.label)")
            #expect(fromFile.userInfoServiceKind == fromRecord.userInfoServiceKind, "\(c.label)")
        }
    }

    @Test func readOnlyFlagsCapabilitiesAndMetadataVersionSuffix() {
        let doc = Self.makeFile(size: -1, fileID: "doc123")
        let docState = ServiceDocumentItemState(file: doc, backendType: "drive", md5Requested: true)
        #expect(docState.isServiceDocument)
        #expect(docState.fileCapabilities == [.allowsReading, .allowsRenaming])
        #expect(docState.fileSystemFlags == [.userReadable])
        #expect(docState.metadataSuffix == [4, ServiceOpenKind.googleDocs.tagByte])
        #expect(docState.userInfoServiceKind == "googleDocs")

        let ordinary = Self.makeFile(size: 1024, mimeType: "application/pdf", fileID: "pdf1", hashes: ["md5": "abc"])
        let ordState = ServiceDocumentItemState(file: ordinary, backendType: "drive", md5Requested: true)
        #expect(!ordState.isServiceDocument)
        #expect(ordState.fileCapabilities == [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting])
        #expect(ordState.fileSystemFlags == [.userReadable, .userWritable])
        #expect(ordState.metadataSuffix.isEmpty)
        #expect(ordState.userInfoServiceKind == nil)

        #expect(ServiceDocumentItemState.ordinary == ordState)
    }

    @Test func preUpgradeFormat4RecordsDecodeAndClassifyAsDocumented() throws {
        // Format-4 record with size -1 on Drive classifies read-only (no kind until next scan populates fileID).
        let legacyDocJSON = Data(#"{"identifier":"gdrive:Spec.docx","name":"Spec.docx","isDir":false,"size":-1,"modTime":100,"keepState":0}"#.utf8)
        let legacyDoc = try JSONDecoder().decode(SyncedItemRecord.self, from: legacyDocJSON)
        #expect(legacyDoc.mimeType == nil)
        #expect(legacyDoc.fileID == nil)
        let docState = ServiceDocumentItemState(record: legacyDoc, backendType: "drive")
        #expect(docState.isServiceDocument)
        #expect(docState.openKind == nil)
        #expect(docState.metadataSuffix == [4, ServiceOpenKind.noKindTagByte])

        // Format-4 record for positive-size link export (no stored mimeType) stays writable until next scan.
        let legacyLinkJSON = Data(#"{"identifier":"gdrive:Form.webloc","name":"Form.webloc","isDir":false,"size":220,"modTime":100,"keepState":0}"#.utf8)
        let legacyLink = try JSONDecoder().decode(SyncedItemRecord.self, from: legacyLinkJSON)
        let linkState = ServiceDocumentItemState(record: legacyLink, backendType: "drive")
        #expect(!linkState.isServiceDocument)
        #expect(linkState.metadataSuffix.isEmpty)
    }

    @Test func workingSetAnchorFormatIsPinnedAt5() {
        // Anchor format 5 covers read-only flags, [4, kindByte] metadata tag,
        // and userInfo.serviceKind together.
        #expect(WorkingSetAnchor.currentFormat == 5)
        let format4 = WorkingSetAnchor.encode(pinSequence: 1, remoteGeneration: 2, format: 4)
        #expect(WorkingSetAnchor.decode(format4).format < WorkingSetAnchor.currentFormat)
    }
}

@Suite("ServiceOpenKind")
struct ServiceOpenKindTests {
    @Test(arguments: [
        ("application/vnd.openxmlformats-officedocument.wordprocessingml.document", ServiceOpenKind.googleDocs),
        ("application/vnd.oasis.opendocument.text", .googleDocs),
        ("application/rtf", .googleDocs),
        ("text/rtf", .googleDocs),
        ("text/markdown", .googleDocs),
        ("application/epub+zip", .googleDocs),
        ("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", .googleSheets),
        ("application/vnd.oasis.opendocument.spreadsheet", .googleSheets),
        ("text/csv", .googleSheets),
        ("text/csv; charset=utf-8", .googleSheets),
        ("text/tab-separated-values", .googleSheets),
        ("application/vnd.openxmlformats-officedocument.presentationml.presentation", .googleSlides),
        ("application/vnd.oasis.opendocument.presentation", .googleSlides),
        // Ambiguous exports, text/plain (Slides exports plain text too), Drawings, Forms, Sites, links, unknown -> Drive.
        ("text/plain", .googleDrive),
        ("text/plain; charset=utf-8", .googleDrive),
        ("application/pdf", .googleDrive),
        ("text/html", .googleDrive),
        ("application/zip", .googleDrive),
        ("image/svg+xml", .googleDrive),
        ("image/png", .googleDrive),
        ("application/json", .googleDrive),
        ("application/x-link-webloc", .googleDrive),
        ("application/x-link-html", .googleDrive),
        ("application/vnd.google-apps.form", .googleDrive),
        ("application/octet-stream", .googleDrive),
        ("", .googleDrive),
    ] as [(String, ServiceOpenKind)])
    func mimeMapsToExpectedKind(mime: String, expected: ServiceOpenKind) {
        #expect(ServiceOpenKind.driveKind(forMimeType: mime) == expected)
    }

    @Test func actualIDValidation() {
        #expect(ServiceOpenKind.actualID(from: "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms")
                == "1BxiMVs0XRA5nFMdKvBdBZjgmUUqptlbs74OgvE2upms")
        #expect(ServiceOpenKind.actualID(from: "target_ID-1\tshortcut_ID-2") == "target_ID-1")
        #expect(ServiceOpenKind.actualID(from: "abc\t../ignored") == "abc")

        for invalid in [nil, "", "\tshortcut", "../etc", "a/b", "has space", "pct%20enc", "id?x=1", "id#frag", "café"] as [String?] {
            #expect(ServiceOpenKind.actualID(from: invalid) == nil, "Expected nil for \(String(describing: invalid))")
        }
    }

    @Test func eligibilityRequiresDriveAndValidID() {
        let docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        #expect(ServiceOpenKind.resolve(backendType: "drive", mimeType: docx, fileID: "ok_1-A") == .googleDocs)
        #expect(ServiceOpenKind.resolve(backendType: "dropbox", mimeType: docx, fileID: "ok_1-A") == nil)
        #expect(ServiceOpenKind.resolve(backendType: nil, mimeType: docx, fileID: "ok_1-A") == nil)
        #expect(ServiceOpenKind.resolve(backendType: "combine", mimeType: docx, fileID: "ok_1-A") == nil)
        #expect(ServiceOpenKind.resolve(backendType: "drive", mimeType: docx, fileID: nil) == nil)
        #expect(ServiceOpenKind.resolve(backendType: "drive", mimeType: docx, fileID: "../bad") == nil)
    }

    @Test func tagBytesAreDistinctAcrossNoKindAndAllKinds() {
        let bytes = [ServiceOpenKind.noKindTagByte] + ServiceOpenKind.allCases.map(\.tagByte)
        #expect(Set(bytes).count == bytes.count)
    }
}

@Suite("WorkingSet Cold Start & Call-Site Memoization")
struct WorkingSetColdStartTests {
    private static func record(_ id: String, size: Int64 = -1) -> SyncedItemRecord {
        SyncedItemRecord(identifier: id, name: (id as NSString).lastPathComponent, isDir: false, size: size, modTime: 100)
    }

    @Test func workingSetResolvesBackendTypeOncePerDistinctParentOnAPage() {
        let lookups = OSAllocatedUnfairLock(initialState: [NSFileProviderItemIdentifier]())
        let session = WorkingSetSession(
            isReady: { true },
            backendType: { container in
                lookups.withLock { $0.append(container) }
                if container.rawValue.contains("gone") { return nil }
                return container.rawValue.contains("gdrive") ? "drive" : "s3"
            }
        )
        let entries = [
            WorkingSetListing.Entry(parent: "#clouds:gdrive/A", record: Self.record("#clouds:gdrive/A/1.docx")),
            WorkingSetListing.Entry(parent: "#clouds:gdrive/A", record: Self.record("#clouds:gdrive/A/2.docx")),
            WorkingSetListing.Entry(parent: "#clouds:gone/C", record: Self.record("#clouds:gone/C/1.docx")),
            WorkingSetListing.Entry(parent: "#clouds:gone/C", record: Self.record("#clouds:gone/C/2.docx")),
            WorkingSetListing.Entry(parent: "#clouds:gdrive/A", record: Self.record("#clouds:gdrive/A/3.docx")),
            WorkingSetListing.Entry(parent: "#clouds:s3/B", record: Self.record("#clouds:s3/B/1.bin")),
            WorkingSetListing.Entry(parent: "#clouds:s3/B", record: Self.record("#clouds:s3/B/2.bin")),
        ]

        // Each parent resolves once per page, including an unresolved (nil) one.
        let page1 = session.prepareListingPage(offset: 0, pageSize: 5, collect: { entries })
        #expect(page1?.slice.map(\.backendType) == ["drive", "drive", nil, nil, "drive"])
        #expect(lookups.withLock { $0 } == [
            NSFileProviderItemIdentifier("#clouds:gdrive/A"),
            NSFileProviderItemIdentifier("#clouds:gone/C"),
        ])

        // The next page reuses the listing (no second collect) with its own cache.
        let page2 = session.prepareListingPage(offset: 5, pageSize: 5, collect: {
            Issue.record("a later page must reuse the cached listing")
            return []
        })
        #expect(page2?.slice.map(\.backendType) == ["s3", "s3"])
        #expect(page2?.end == entries.count)
        #expect(lookups.withLock { $0 }.count == 3)
        session.finishListing()
    }

    @Test func searchParentCacheResolvesOncePerDistinctParent() {
        var cache = ParentBackendCache<String>()
        var resolved: [String] = []
        let paths = ["g/a/1.docx", "g/a/2.docx", "g/b/3.docx", "s/c/4.txt", "g/a/5.docx"]
        let results = paths.map { path -> String? in
            let parent = (path as NSString).deletingLastPathComponent
            return cache.resolve(parent) { key in
                resolved.append(key)
                return key.hasPrefix("g/") ? "drive" : "s3"
            }
        }
        #expect(results == ["drive", "drive", "drive", "s3", "drive"])
        #expect(resolved == ["g/a", "g/b", "s/c"])

        // Unresolved (nil) backends are also memoized so each distinct parent resolves once.
        var unresolvedCalls = 0
        #expect(cache.resolve("gone/dir") { _ in unresolvedCalls += 1; return nil } == nil)
        #expect(cache.resolve("gone/dir") { _ in unresolvedCalls += 1; return nil } == nil)
        #expect(unresolvedCalls == 1)
    }

    @Test func unmarkedCapabilitiesFailWorkingSetBeforeAdvancing() async {
        let collected = OSAllocatedUnfairLock(initialState: false)
        let ranPinOrScan = OSAllocatedUnfairLock(initialState: false)
        let notReadyFired = OSAllocatedUnfairLock(initialState: false)
        let cancelledFired = OSAllocatedUnfairLock(initialState: false)

        let unmarked: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: nil),
        ]
        #expect(!CapabilitiesMarker.isReady(entries: unmarked, remoteName: "gdrive"))

        let session = WorkingSetSession(
            isReady: { CapabilitiesMarker.isReady(entries: unmarked, remoteName: "gdrive") },
            backendType: { _ in "drive" }
        )

        // enumerateItems fails before collecting snapshots.
        let page = session.prepareListingPage(offset: 0, pageSize: 10, collect: {
            collected.withLock { $0 = true }
            return []
        })
        #expect(page == nil)
        #expect(!collected.withLock { $0 })

        // enumerateChanges check precedes the pin branch, scan, and takeNewlyListed.
        let task = session.runChangesTask(onCancelled: {
            cancelledFired.withLock { $0 = true }
        }, onNotReady: {
            notReadyFired.withLock { $0 = true }
        }, onReady: {
            ranPinOrScan.withLock { $0 = true }
        })
        await task.value
        #expect(notReadyFired.withLock { $0 })
        #expect(!ranPinOrScan.withLock { $0 })
        #expect(!cancelledFired.withLock { $0 })
    }

    @Test func markedCombineWithDeletedMemberIsReadyAndEnumeratesWithZeroRPCs() async {
        let entries: [String: CloudCapabilities.Entry] = [
            "comb": .init(
                shareLinks: false,
                fixedTopLevel: true,
                memberTargets: ["g": "gdrive:", "gone": "deleted:"],
                backendType: "combine",
                schemaVersion: 1
            ),
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
        ]
        #expect(CapabilitiesMarker.isReady(entries: entries, remoteName: "comb"))
        let router = MemberRouter(remoteName: "comb", entries: entries)
        let session = WorkingSetSession(
            isReady: { CapabilitiesMarker.isReady(entries: entries, remoteName: "comb") },
            backendType: { container in
                let raw = container.rawValue
                let path = raw.hasPrefix("comb:") ? String(raw.dropFirst("comb:".count)) : ""
                return router.listing(path).leaf.backendType
            }
        )
        let listing = [
            WorkingSetListing.Entry(parent: "comb:g", record: Self.record("comb:g/Doc.docx")),
            WorkingSetListing.Entry(parent: "comb:gone", record: Self.record("comb:gone/Old.docx")),
        ]
        let page = session.prepareListingPage(offset: 0, pageSize: 50, collect: { listing })
        #expect(page?.slice.count == 2)
        #expect(page?.slice[0].backendType == "drive")
        #expect(page?.slice[1].backendType == nil)

        // Deleted member's -1 item still classifies conservatively as read-only.
        let deletedMemberState = ServiceDocumentItemState(record: listing[1].record, backendType: page?.slice[1].backendType ?? nil)
        #expect(deletedMemberState.isServiceDocument)
        #expect(deletedMemberState.openKind == nil)

        // enumerateChanges runs onReady (zero RPCs required to pass readiness).
        let readyRan = OSAllocatedUnfairLock(initialState: false)
        let task = session.runChangesTask(onCancelled: {}, onNotReady: {}, onReady: {
            readyRan.withLock { $0 = true }
        })
        await task.value
        #expect(readyRan.withLock { $0 })
    }

    @Test func invalidateCancelsActiveChangesTask() async {
        let started = AsyncStream<Void>.makeStream()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let session = WorkingSetSession(isReady: { true }, backendType: { _ in "drive" })

        let task = session.runChangesTask(onCancelled: {}, onNotReady: {}, onReady: {
            started.continuation.yield()
            do {
                try await Task.sleep(for: .seconds(30))
            } catch is CancellationError {
                cancelled.withLock { $0 = true }
            } catch {}
        })

        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        session.invalidate()
        await task.value
        #expect(cancelled.withLock { $0 })
    }

    @Test func cancellationBeforeOnReadyStartsInvokesOnCancelledExactlyOnce() async {
        let sessionBox = OSAllocatedUnfairLock<WorkingSetSession?>(initialState: nil)
        let cancelledCount = OSAllocatedUnfairLock(initialState: 0)
        let notReadyCount = OSAllocatedUnfairLock(initialState: 0)
        let readyCount = OSAllocatedUnfairLock(initialState: 0)

        let session = WorkingSetSession(
            isReady: {
                // Invalidate before `onReady` can begin; the session must
                // still finish the observer once via `onCancelled`.
                sessionBox.withLock { $0 }?.invalidate()
                return true
            },
            backendType: { _ in "drive" }
        )
        sessionBox.withLock { $0 = session }

        let task = session.runChangesTask(onCancelled: {
            cancelledCount.withLock { $0 += 1 }
        }, onNotReady: {
            notReadyCount.withLock { $0 += 1 }
        }, onReady: {
            readyCount.withLock { $0 += 1 }
        })
        await task.value

        #expect(cancelledCount.withLock { $0 } == 1)
        #expect(notReadyCount.withLock { $0 } == 0)
        #expect(readyCount.withLock { $0 } == 0)
    }

    @Test func setActiveTaskAndRunTasksAfterInvalidateCancelImmediatelyWithoutStoring() async {
        let session = WorkingSetSession(isReady: { true }, backendType: { _ in "drive" })
        session.invalidate()

        // Direct setActiveTask after invalidate() cancels immediately.
        let manualTask = Task<Void, Never> {
            _ = try? await Task.sleep(for: .seconds(30))
        }
        session.setActiveTask(manualTask)
        #expect(manualTask.isCancelled)
        await manualTask.value

        // runChangesTask after invalidate() cancels immediately and finishes via onCancelled once.
        let changesCancelled = OSAllocatedUnfairLock(initialState: 0)
        let changesNotReady = OSAllocatedUnfairLock(initialState: 0)
        let changesReady = OSAllocatedUnfairLock(initialState: 0)
        let changesTask = session.runChangesTask(onCancelled: {
            changesCancelled.withLock { $0 += 1 }
        }, onNotReady: {
            changesNotReady.withLock { $0 += 1 }
        }, onReady: {
            changesReady.withLock { $0 += 1 }
        })
        #expect(changesTask.isCancelled)
        await changesTask.value
        #expect(changesCancelled.withLock { $0 } == 1)
        #expect(changesNotReady.withLock { $0 } == 0)
        #expect(changesReady.withLock { $0 } == 0)

        // runTask (enumerateItems path) after invalidate() cancels immediately and finishes via onCancelled once.
        let itemsCancelled = OSAllocatedUnfairLock(initialState: 0)
        let itemsWork = OSAllocatedUnfairLock(initialState: 0)
        let itemsTask = session.runTask(onCancelled: {
            itemsCancelled.withLock { $0 += 1 }
        }, work: {
            itemsWork.withLock { $0 += 1 }
        })
        #expect(itemsTask.isCancelled)
        await itemsTask.value
        #expect(itemsCancelled.withLock { $0 } == 1)
        #expect(itemsWork.withLock { $0 } == 0)
    }

    @Test func prepareListingPageDoesNotHoldLockDuringCollectOrBackendResolution() {
        // NSLock is non-recursive, so calling invalidate() inside collect() and
        // resolveBackend() would deadlock if prepareListingPage held the lock.
        let sessionBox = OSAllocatedUnfairLock<WorkingSetSession?>(initialState: nil)
        let resolvedInCallback = OSAllocatedUnfairLock(initialState: false)
        let session1 = WorkingSetSession(
            isReady: { true },
            backendType: { _ in
                resolvedInCallback.withLock { $0 = true }
                return "drive"
            }
        )
        sessionBox.withLock { $0 = session1 }
        let entries = [
            WorkingSetListing.Entry(parent: "gdrive:A", record: Self.record("gdrive:A/1.docx")),
        ]
        let page1 = session1.prepareListingPage(offset: 0, pageSize: 10, collect: {
            sessionBox.withLock { $0 }?.invalidate()
            return entries
        })
        #expect(page1?.slice.count == 1)
        #expect(resolvedInCallback.withLock { $0 })

        let sessionBox2 = OSAllocatedUnfairLock<WorkingSetSession?>(initialState: nil)
        let session2 = WorkingSetSession(
            isReady: { true },
            backendType: { _ in
                sessionBox2.withLock { $0 }?.invalidate()
                return "drive"
            }
        )
        sessionBox2.withLock { $0 = session2 }
        let page2 = session2.prepareListingPage(offset: 0, pageSize: 10, collect: { entries })
        #expect(page2?.slice.map(\.backendType) == ["drive"])
    }
}

@Suite("DomainFS listWithLeaf & searchHits")
struct DomainFSServiceDocTests {
    private final class StubRclone: DomainRclone, @unchecked Sendable {
        var listResult: [FileItem] = []
        var searchResults: [String: [FileItem]] = [:]
        let calls = OSAllocatedUnfairLock(initialState: [String]())

        func listFiles(fs: String, remote: String, recurse: Bool, filesOnly: Bool, hashTypes: [String], timeout: TimeInterval?) async throws -> [FileItem] {
            calls.withLock { $0.append("list:\(fs):\(remote):\(hashTypes.joined(separator: ","))") }
            return listResult
        }

        func item(fs: String, remote: String, hashTypes: [String]) async throws -> FileItem? { nil }

        func search(fs: String, query: String, hashTypes: [String]) async throws -> [FileItem] {
            calls.withLock { $0.append("search:\(fs):\(hashTypes.joined(separator: ","))") }
            return searchResults[fs] ?? []
        }

        func combineUpstreams(fs: String) async throws -> [CombineUpstream]? { nil }
        func publicLinkLocation(fs: String, remote: String) async throws -> (fs: String, remote: String) { (fs, remote) }
    }

    @Test func listWithLeafReturnsResolvedLeafOnceForContainer() async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
            "comb": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["g": "gdrive:Work"], backendType: "combine", schemaVersion: 1),
        ]
        let stub = StubRclone()
        stub.listResult = [
            FileItem(path: "Doc.docx", name: "Doc.docx", size: -1, mimeType: "application/pdf",
                     modTime: nil, isDir: false, fileID: "d1", qualifiedRemotePath: "Doc.docx"),
        ]
        let fs = DomainFS(client: stub, remoteName: "comb", entries: entries)
        let (files, leaf) = try await fs.listWithLeaf("g")
        #expect(files.count == 1)
        #expect(leaf.backendType == "drive")
        #expect(leaf.requestsMD5)
        #expect(stub.calls.withLock { $0 } == ["list:gdrive:Work::md5"])
    }

    @Test func searchHitsCarryFalseMD5ForMixedNestedCombineSoPlainWeblocStaysWritable() async throws {
        // Routed nested combines expand to their leaves; reach the mixed combine
        // through an alias so rclone searches it as one mixed combine without MD5.
        let entries: [String: CloudCapabilities.Entry] = [
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
            "s3": .init(shareLinks: false, backendType: "s3", schemaVersion: 1),
            "mix": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["g": "gdrive:", "s": "s3:b"], backendType: "combine", schemaVersion: 1),
            "mixAlias": .init(shareLinks: false, backendType: "alias", aliasTarget: "mix:", schemaVersion: 1),
            "outer": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["m": "mixAlias:", "direct": "gdrive:"], backendType: "combine", schemaVersion: 1),
        ]
        let stub = StubRclone()
        stub.searchResults["mixAlias:"] = [
            FileItem(path: "g/Bookmark.webloc", name: "Bookmark.webloc", size: 220,
                     mimeType: "application/x-link-webloc", modTime: nil, isDir: false,
                     fileID: "f1", qualifiedRemotePath: "g/Bookmark.webloc", hashes: nil),
            FileItem(path: "g/Spec.docx", name: "Spec.docx", size: -1,
                     mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                     modTime: nil, isDir: false, fileID: "d1", qualifiedRemotePath: "g/Spec.docx", hashes: nil),
        ]
        stub.searchResults["gdrive:"] = [
            FileItem(path: "Form.webloc", name: "Form.webloc", size: 220,
                     mimeType: "application/x-link-webloc", modTime: nil, isDir: false,
                     fileID: "f2", qualifiedRemotePath: "Form.webloc", hashes: nil),
        ]

        let fs = DomainFS(client: stub, remoteName: "outer", entries: entries)
        let hits = try await fs.searchHits("q") { _, _ in }

        let nestedWebloc = try #require(hits.first(where: { $0.file.path == "m/g/Bookmark.webloc" }))
        #expect(!nestedWebloc.md5Requested)
        let nestedWeblocState = ServiceDocumentItemState(file: nestedWebloc.file, backendType: "drive", md5Requested: nestedWebloc.md5Requested)
        #expect(!nestedWeblocState.isServiceDocument)

        // Size -1 inside the mixed nested combine is still a service document.
        let nestedDoc = try #require(hits.first(where: { $0.file.path == "m/g/Spec.docx" }))
        #expect(!nestedDoc.md5Requested)
        let nestedDocState = ServiceDocumentItemState(file: nestedDoc.file, backendType: "drive", md5Requested: nestedDoc.md5Requested)
        #expect(nestedDocState.isServiceDocument)

        // Direct Drive hit requested MD5 -> missing MD5 on link MIME IS a service document.
        let directLink = try #require(hits.first(where: { $0.file.path == "direct/Form.webloc" }))
        #expect(directLink.md5Requested)
        let directLinkState = ServiceDocumentItemState(file: directLink.file, backendType: "drive", md5Requested: directLink.md5Requested)
        #expect(directLinkState.isServiceDocument)
    }
}
