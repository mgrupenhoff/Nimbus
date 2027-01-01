import Foundation
import RcloneKit

/// Why a Google document can't be exported as asked.
enum GoogleExportError: LocalizedError, Equatable {
    case notExportable(title: String)
    case notFound(title: String)
    case formatNotOffered(format: String, title: String)
    case nameClash(fileName: String)

    var errorDescription: String? {
        switch self {
        case .notExportable(let title):
            String(
                localized: "Google doesn't offer a file export for “\(title)”. You can open it in Google Drive instead.",
                comment: "Error when Export As… is used on a Google document that has no export formats, such as a Form. The placeholder is the document's name.")
        case .notFound(let title):
            String(
                localized: "“\(title)” is no longer in the cloud. Reload the folder and try again.",
                comment: "Error when Export As… finds that the Google document was deleted or renamed since the folder was listed. The placeholder is the document's name.")
        case .formatNotOffered(let format, let title):
            String(
                localized: "Google doesn't offer \(format) for “\(title)”. Choose another format.",
                comment: "Error when Google refuses one export format for a document. The first placeholder is the name of a file format such as PDF (.pdf), the second the document's name.")
        case .nameClash(let fileName):
            String(
                localized: "A file named “\(fileName)” is next to this document in the cloud, so Nimbus can't tell them apart. Rename one of them and try again.",
                comment: "Error when Export As… can't tell a Google document's export from another file of the same name in the cloud. The placeholder is that file name.")
        }
    }
}

/// Export As… for a Google document in the browser: `prepare` checks the
/// document before the save panel, `export` starts the rclone job that writes
/// the chosen format on this Mac. Nothing is written to the cloud.
///
/// rclone lists a Google document under one export name (`Report.pdf`) and
/// gives its other formats only when told the one to use
/// (`export_formats=<ext>`), so both steps go through a router that routes the
/// path to the Drive leaf with that single format.
@MainActor
final class GoogleExporter: DocumentExporter {
    /// Test seam: the rclone calls an export needs. `RcloneClient` makes the
    /// real ones.
    @MainActor
    protocol RcloneInterface: AnyObject {
        func itemWithMetadata(fs: String, remote: String) async throws -> FileItem?
        func startCopyFile(_ request: CopyFileRequest) async throws -> Int
    }

    private let transferStore: TransferStore
    private let rclone: RcloneInterface
    private let router: MemberRouter

    /// `router` is the browser's for the cloud being listed (no overrides).
    init(transferStore: TransferStore, rclone: RcloneInterface, router: MemberRouter) {
        self.transferStore = transferStore
        self.rclone = rclone
        self.router = router
    }

    /// Asks Google what `file` is. Its kind comes from Google's own content
    /// type, not from the listing, which shows only one export of it.
    func prepare(file: FileItem, document: ServiceDocument) async throws -> PreparedExport {
        let title = document.name
        let listing = document.suffix.isEmpty ? router : router.exporting(only: String(document.suffix.dropFirst()))
        guard let (source, _) = try await statLeaf(file.path, router: listing, title: title, actualID: document.target.actualID, clash: file.name) else {
            throw GoogleExportError.notFound(title: title)
        }
        guard
            let mimeType = source.metadata?["content-type"],
            let kind = GoogleExport.Kind(nativeMimeType: mimeType)
        else {
            throw GoogleExportError.notExportable(title: title)
        }
        return PreparedExport(
            formats: GoogleExport.formats(for: kind),
            initial: GoogleExport.initialFormat(for: kind, configured: router.configuredExportFormats(file.path)),
            title: title,
            path: file.path,
            fileID: document.target.actualID
        )
    }

    /// Starts the job that writes `prepared` as `format` at `destination` and
    /// returns its id.
    @discardableResult
    func export(_ prepared: PreparedExport, as format: ExportFormat, to destination: URL) async throws -> Int {
        let fileName = format.fileName(title: prepared.title)
        let folder = (prepared.path as NSString).deletingLastPathComponent
        let path = folder.isEmpty ? fileName : "\(folder)/\(fileName)"
        let exporting = router.exporting(only: format.ext)

        guard let (_, location) = try await statLeaf(path, router: exporting, title: prepared.title, actualID: prepared.fileID, clash: fileName) else {
            throw GoogleExportError.formatNotOffered(format: format.label, title: prepared.title)
        }

        let request = CopyFileRequest(
            srcFs: location.fs,
            srcRemote: location.remote,
            dstFs: MacDownloader.folderPath(destination.deletingLastPathComponent()),
            dstRemote: destination.lastPathComponent,
            ignoreTimes: true
        )
        let jobId = try await rclone.startCopyFile(request)
        transferStore.addTransfer(
            jobId: jobId,
            operation: .copy,
            srcFs: "\(router.remoteName):\(prepared.path)",
            dstFs: TransferEndpoint.local(path: request.dstFs).appending(request.dstRemote).fs,
            request: .copyFile(request)
        )
        return jobId
    }

    /// Stats `path`, with its metadata, on its Drive leaf under `router`: nil
    /// when nothing is there, a name clash when it is another file than
    /// `actualID`.
    private func statLeaf(
        _ path: String, router: MemberRouter, title: String, actualID: String, clash: String
    ) async throws -> (FileItem, MemberLocation)? {
        let location = try driveLocation(path, router: router, title: title)
        guard let found = try await rclone.itemWithMetadata(fs: location.fs, remote: location.remote) else {
            return nil
        }
        guard ServiceOpenKind.actualID(from: found.fileID) == actualID else {
            throw GoogleExportError.nameClash(fileName: clash)
        }
        return (found, location)
    }

    /// Where `path` is on its Drive leaf under `router`; anything that isn't a
    /// Drive file (a combine's root, an unknown folder, another backend) can't
    /// be exported.
    private func driveLocation(_ path: String, router: MemberRouter, title: String) throws -> MemberLocation {
        let (route, leaf) = router.routing(path)
        switch route {
        case .whole(let location), .member(let location):
            if leaf.backendType == "drive" { return location }
        case .root, .topLevel, .unknownFolder:
            break
        }
        throw GoogleExportError.notExportable(title: title)
    }
}

extension RcloneClient: GoogleExporter.RcloneInterface {}
