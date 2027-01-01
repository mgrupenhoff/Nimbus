import AppKit
import FileProvider
import Observation
import RcloneKit

/// Export As… in the browser and Finder: checks the document, asks where to
/// save it and in which format, then starts the export as a transfer. A
/// document says whether it offers this (`ServiceDocument.offersExport`).
@MainActor
@Observable
final class DocumentExport {
    static let failureTitle = String(localized: "Couldn't Export", comment: "Title of the alert shown when Export As… fails to save a Google document as a file.")

    /// From checking the document until its transfer starts; another export
    /// meanwhile is ignored.
    private(set) var isRunning = false
    /// While the cloud is asked about the document, before the save panel.
    private(set) var isPreparing = false

    func run(
        _ file: FileItem, document: ServiceDocument, router: MemberRouter,
        transferStore: TransferStore, client: RcloneClient, window: NSWindow?
    ) async throws {
        guard !isRunning else { return }
        guard let features = router.routing(file.path).leaf.features else { throw NSFileProviderError(.noSuchItem) }
        (isRunning, isPreparing) = (true, true)
        defer { (isRunning, isPreparing) = (false, false) }
        let exporter = features.documentExporter(transferStore: transferStore, client: client, router: router)
        let prepared = try await exporter.prepare(file: file, document: document)
        isPreparing = false
        guard let (format, url) = await ExportSavePanel.run(prepared: prepared, window: window) else { return }
        try await exporter.export(prepared, as: format, to: url)
    }

    /// Exports the document `link` names by its path in Finder, where it can
    /// have another name than in the browser, and shows an alert if it can't.
    func run(_ link: NimbusLink, transferStore: TransferStore, client: RcloneClient) async {
        guard !isRunning else { return }
        let window = NSApp.mainWindow
        do {
            let finder = try DomainFS.resolvedFinder(client: client, remoteName: link.remote)
            let md5Requested = finder.router.routing(link.path).leaf.requestsMD5
            guard let file = try await finder.item(link.path),
                  let document = ServiceDocument.resolve(file, router: finder.router, md5Requested: md5Requested)
            else { throw NSFileProviderError(.noSuchItem) }
            try await run(
                file, document: document, router: DomainFS.plain(client: client, remoteName: link.remote).router,
                transferStore: transferStore, client: client, window: window)
        } catch {
            let alert = NSAlert()
            alert.messageText = Self.failureTitle
            alert.informativeText = NimbusError.classify(error).message
            alert.runModal()
        }
    }
}
