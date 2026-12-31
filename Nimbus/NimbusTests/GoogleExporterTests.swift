import Foundation
import RcloneKit
import Testing
@testable import Nimbus

@MainActor
private final class RecordingExportRclone: GoogleExporter.RcloneInterface {
    struct Stat: Equatable {
        let fs: String
        let remote: String
    }

    var stats: [Stat] = []
    var copies: [CopyFileRequest] = []
    /// What every stat answers.
    var found: FileItem?

    func itemWithMetadata(fs: String, remote: String) async throws -> FileItem? {
        stats.append(Stat(fs: fs, remote: remote))
        return found
    }

    func startCopyFile(_ request: CopyFileRequest) async throws -> Int {
        copies.append(request)
        return 77
    }
}

@Suite("GoogleExporter")
@MainActor
struct GoogleExporterTests {
    private static let docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    private static let sheet = "application/vnd.google-apps.spreadsheet"
    private static let document = "application/vnd.google-apps.document"
    private static let form = "application/vnd.google-apps.form"

    private let rclone = RecordingExportRclone()
    private let transfers = TransferStore(history: InMemoryTransferHistory())

    private static func file(_ path: String, id: String = "1AbC", mimeType: String = docx, metadata: String? = nil) -> FileItem {
        FileItem(path: path, name: (path as NSString).lastPathComponent, size: -1, mimeType: mimeType, modTime: nil,
                 isDir: false, fileID: id, qualifiedRemotePath: "gdrive:\(path)",
                 metadata: metadata.map { ["content-type": $0] })
    }

    private static func serviceDocument(_ file: FileItem) throws -> ServiceDocument {
        let state = ServiceDocumentItemState(file: file, backendType: "drive", md5Requested: true)
        return try #require(ServiceDocument(googleFile: file, state: state))
    }

    private static func entries(exportFormats: String? = nil) -> [String: CloudCapabilities.Entry] {
        ["gdrive": .init(shareLinks: true, backendType: "drive", exportFormats: exportFormats, schemaVersion: 1)]
    }

    private func exporter(entries: [String: CloudCapabilities.Entry] = entries(), cloud: String = "gdrive") -> GoogleExporter {
        GoogleExporter(
            transferStore: transfers, rclone: rclone,
            router: MemberRouter(remoteName: cloud, entries: entries))
    }

    private func prepared(_ exporter: GoogleExporter, path: String = "Folder/Report.docx", metadata: String = document) async throws -> PreparedExport {
        rclone.found = Self.file(path, metadata: metadata)
        let listed = Self.file(path)
        return try await exporter.prepare(file: listed, document: Self.serviceDocument(listed))
    }

    private func parsed(_ fs: String) throws -> RcloneConnectionString {
        try RcloneConnectionString(parsing: fs)
    }

    // MARK: - prepare

    @Test func prepareReadsKindAndInitial() async throws {
        let exporter = exporter(entries: Self.entries(exportFormats: "ods"))
        rclone.found = Self.file("Budget.xlsx", metadata: Self.sheet)
        let listed = Self.file("Budget.xlsx")
        let prepared = try await exporter.prepare(file: listed, document: Self.serviceDocument(listed))

        #expect(prepared.initial.ext == "ods")
        #expect(prepared.formats == GoogleExport.formats(for: .sheets))
        #expect(prepared.title == "Budget")
        #expect(prepared.path == "Budget.xlsx")
        #expect(prepared.fileID == "1AbC")

        let stat = try #require(rclone.stats.first)
        #expect(rclone.stats.count == 1)
        #expect(stat.remote == "Budget.xlsx")
        let fs = try parsed(stat.fs)
        #expect(fs.name == "gdrive")
        #expect(fs.params["export_formats"] == "xlsx")
    }

    @Test func kindFromMetadataNotListing() async throws {
        let exporter = exporter()
        rclone.found = Self.file("Report.pdf", mimeType: "application/pdf", metadata: Self.document)
        let listed = Self.file("Report.pdf", mimeType: "application/pdf")
        let doc = try Self.serviceDocument(listed)
        #expect(doc.kindLabel == GoogleDocumentKind.other.label)
        #expect(try await exporter.prepare(file: listed, document: doc).formats == GoogleExport.formats(for: .docs))
    }

    @Test func prepareRefusesForms() async throws {
        rclone.found = Self.file("Survey.docx", metadata: Self.form)
        let listed = Self.file("Survey.docx")
        await #expect(throws: GoogleExportError.notExportable(title: "Survey")) {
            try await exporter().prepare(file: listed, document: Self.serviceDocument(listed))
        }
    }

    @Test func prepareReportsAMissingDocumentAsNotFound() async throws {
        let exporter = exporter()
        rclone.found = nil
        let listed = Self.file("Report.docx")
        await #expect(throws: GoogleExportError.notFound(title: "Report")) {
            try await exporter.prepare(file: listed, document: Self.serviceDocument(listed))
        }
    }

    @Test func prepareReportsAnotherFileAsANameClash() async throws {
        let exporter = exporter()
        rclone.found = Self.file("Report.docx", id: "2Other", metadata: Self.document)
        let listed = Self.file("Report.docx")
        await #expect(throws: GoogleExportError.nameClash(fileName: "Report.docx")) {
            try await exporter.prepare(file: listed, document: Self.serviceDocument(listed))
        }
    }

    @Test func prepareRefusesANonDriveLeaf() async throws {
        let exporter = exporter(entries: ["gdrive": .init(shareLinks: false, backendType: "s3", schemaVersion: 1)])
        let listed = Self.file("Report.docx")
        await #expect(throws: GoogleExportError.notExportable(title: "Report")) {
            try await exporter.prepare(file: listed, document: Self.serviceDocument(listed))
        }
        #expect(rclone.stats.isEmpty)
    }

    // MARK: - export

    @Test func exportBuildsSourceAndJob() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter, path: "Folder/Report.pdf")
        rclone.stats.removeAll()
        rclone.found = Self.file("Folder/Report.pdf")
        let pdf = try #require(prepared.formats.first { $0.ext == "pdf" })

        let job = try await exporter.export(prepared, as: pdf, to: URL(filePath: "/Users/me/Desktop/Quarterly.pdf"))

        #expect(job == 77)
        let stat = try #require(rclone.stats.first)
        #expect(rclone.stats.count == 1)
        #expect(stat.remote == "Folder/Report.pdf")
        let request = try #require(rclone.copies.first)
        #expect(rclone.copies.count == 1)
        #expect(request.srcFs == stat.fs)
        #expect(request.srcRemote == "Folder/Report.pdf")
        let fs = try parsed(request.srcFs)
        #expect(fs.name == "gdrive")
        #expect(fs.params["export_formats"] == "pdf")
        #expect(fs.params["formats"] == "")
        #expect(request.dstFs == "/Users/me/Desktop")
        #expect(request.dstRemote == "Quarterly.pdf")

        #expect(transfers.transfers.count == 1)
        let transfer = try #require(transfers.transfers.first)
        #expect(transfer.jobID == 77)
        #expect(transfer.operation == .copy)
        #expect(transfer.srcFs == "gdrive:Folder/Report.pdf")
        #expect(transfer.dstFs == "/Users/me/Desktop/Quarterly.pdf")
    }

    @Test func exportReplacesTheListedSuffix() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter, path: "Folder/Report.docx")
        rclone.found = Self.file("Folder/Report.pdf")
        let pdf = try #require(prepared.formats.first { $0.ext == "pdf" })
        try await exporter.export(prepared, as: pdf, to: URL(filePath: "/tmp/Report.pdf"))
        #expect(rclone.copies.first?.srcRemote == "Folder/Report.pdf")
        #expect(transfers.transfers.first?.srcFs == "gdrive:Folder/Report.docx")
    }

    /// Finder's Export As…: Finder lists the document as a link.
    @Test func aDocumentListedAsALinkIsExportedInItsOwnFormats() async throws {
        let exporter = exporter()
        let link = Self.file("Folder/Report.webloc", mimeType: "application/x-link-webloc")
        rclone.found = Self.file("Folder/Report.webloc", mimeType: "application/x-link-webloc", metadata: Self.document)
        let prepared = try await exporter.prepare(file: link, document: Self.serviceDocument(link))
        #expect(prepared.formats == GoogleExport.formats(for: .docs))
        #expect(prepared.title == "Report")
        #expect(try parsed(try #require(rclone.stats.first).fs).params["export_formats"] == "webloc")

        rclone.found = Self.file("Folder/Report.docx")
        try await exporter.export(prepared, as: prepared.initial, to: URL(filePath: "/tmp/Report.docx"))
        #expect(rclone.copies.first?.srcRemote == "Folder/Report.docx")
    }

    @Test func exportRequestIgnoresTimes() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter)
        rclone.found = Self.file("Folder/Report.docx")
        try await exporter.export(prepared, as: prepared.initial, to: URL(filePath: "/tmp/Report.docx"))
        let request = try #require(rclone.copies.first)
        #expect(request.ignoreTimes)
        let config = request.parameters["_config"] as? [String: any Sendable]
        #expect(config?["IgnoreTimes"] as? Bool == true)
    }

    @Test func formatNotOfferedWhenStatFindsNothing() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter)
        rclone.found = nil
        let epub = ExportFormat(ext: "epub", label: "EPUB (.epub)")
        await #expect(throws: GoogleExportError.formatNotOffered(format: "EPUB (.epub)", title: "Report")) {
            try await exporter.export(prepared, as: epub, to: URL(filePath: "/tmp/Report.epub"))
        }
        #expect(rclone.copies.isEmpty)
        #expect(transfers.transfers.isEmpty)
    }

    @Test func refusesWhenPathIsAnotherFile() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter, path: "Report.docx")
        rclone.found = Self.file("Report.pdf", id: "2Other")
        let pdf = try #require(prepared.formats.first { $0.ext == "pdf" })
        await #expect(throws: GoogleExportError.nameClash(fileName: "Report.pdf")) {
            try await exporter.export(prepared, as: pdf, to: URL(filePath: "/tmp/Report.pdf"))
        }
        #expect(rclone.copies.isEmpty)
        #expect(transfers.transfers.isEmpty)
    }

    @Test func aShortcutIsComparedByItsTarget() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter, path: "Report.docx")
        rclone.found = Self.file("Report.docx", id: "1AbC\tshortcut9")
        try await exporter.export(prepared, as: prepared.initial, to: URL(filePath: "/tmp/Report.docx"))
        #expect(rclone.copies.count == 1)
    }

    @Test func exportThroughCombineMember() async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["docs": "gdrive:Work"],
                          backendType: "combine", schemaVersion: 1),
            "gdrive": .init(shareLinks: true, backendType: "drive", schemaVersion: 1),
        ]
        let exporter = exporter(entries: entries, cloud: "work")
        let prepared = try await prepared(exporter, path: "docs/Plans/Report.docx")
        rclone.found = Self.file("Plans/Report.pdf")
        let pdf = try #require(prepared.formats.first { $0.ext == "pdf" })
        try await exporter.export(prepared, as: pdf, to: URL(filePath: "/tmp/Report.pdf"))

        let request = try #require(rclone.copies.first)
        let fs = try parsed(request.srcFs)
        #expect(fs.name == "gdrive")
        #expect(fs.params["export_formats"] == "pdf")
        #expect(fs.path == "Work")
        #expect(request.srcRemote == "Plans/Report.pdf")
        #expect(transfers.transfers.first?.srcFs == "work:docs/Plans/Report.docx")
    }

    @Test func aCombineRootIsNotExportable() async throws {
        let entries: [String: CloudCapabilities.Entry] = [
            "work": .init(shareLinks: false, fixedTopLevel: true, memberTargets: ["docs": "gdrive:Work"],
                          backendType: "combine", schemaVersion: 1),
        ]
        let exporter = exporter(entries: entries, cloud: "work")
        let listed = Self.file("Report.docx")
        await #expect(throws: GoogleExportError.notExportable(title: "Report")) {
            try await exporter.prepare(file: listed, document: Self.serviceDocument(listed))
        }
    }

    @Test func aTitleWithDotsKeepsThemInTheSource() async throws {
        let exporter = exporter()
        let prepared = try await prepared(exporter, path: "Q1.2026 plan.docx")
        #expect(prepared.title == "Q1.2026 plan")
        rclone.found = Self.file("Q1.2026 plan.pdf")
        let pdf = try #require(prepared.formats.first { $0.ext == "pdf" })
        try await exporter.export(prepared, as: pdf, to: URL(filePath: "/tmp/Q1.2026 plan.pdf"))
        #expect(rclone.copies.first?.srcRemote == "Q1.2026 plan.pdf")
    }

    @Test func aDocumentWithoutSuffixIsStatedPlainAndExportedWithItsExtension() async throws {
        let exporter = exporter()
        let native = Self.file("Folder/Notes", mimeType: Self.document, metadata: Self.document)
        let doc = try Self.serviceDocument(native)
        #expect(doc.suffix.isEmpty)
        rclone.found = native
        let prepared = try await exporter.prepare(file: native, document: doc)

        let stat = try #require(rclone.stats.first)
        #expect(try parsed(stat.fs).params["export_formats"] == nil)
        #expect(stat.remote == "Folder/Notes")

        rclone.found = Self.file("Folder/Notes.pdf")
        let pdf = try #require(prepared.formats.first { $0.ext == "pdf" })
        try await exporter.export(prepared, as: pdf, to: URL(filePath: "/tmp/Notes.pdf"))
        #expect(rclone.copies.first?.srcRemote == "Folder/Notes.pdf")
    }
}
