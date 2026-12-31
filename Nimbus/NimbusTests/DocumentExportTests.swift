import FileProvider
import RcloneKit
import Testing
@testable import Nimbus

@Suite("DocumentExport")
@MainActor
struct DocumentExportTests {
    /// Finder's Export As… looks the cloud up again after finding the document:
    /// when that fails, it must say so instead of doing nothing.
    @Test func anUnknownCloudIsAnError() async throws {
        let file = FileItem(
            path: "Report.docx", name: "Report.docx", size: -1, mimeType: "application/vnd.google-apps.document",
            modTime: nil, isDir: false, fileID: "1AbC", qualifiedRemotePath: "cloud:Report.docx")
        let state = ServiceDocumentItemState(file: file, backendType: "drive", md5Requested: true)
        let document = try #require(GoogleDrive().serviceDocument(for: file, state: state))

        await #expect(throws: NSFileProviderError.self) {
            try await DocumentExport().run(
                file, document: document, router: MemberRouter(remoteName: "cloud", entries: [:]),
                transferStore: TransferStore(history: InMemoryTransferHistory()), client: RcloneClient(), window: nil)
        }
    }
}
