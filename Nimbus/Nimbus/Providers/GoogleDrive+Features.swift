import RcloneKit

extension GoogleDrive: ProviderFeatures {
    func serviceDocument(for file: FileItem, state: ServiceDocumentItemState) -> ServiceDocument? {
        ServiceDocument(googleFile: file, state: state)
    }

    func documentExporter(transferStore: TransferStore, client: RcloneClient, router: MemberRouter) -> any DocumentExporter {
        GoogleExporter(transferStore: transferStore, rclone: client, router: router)
    }
}
