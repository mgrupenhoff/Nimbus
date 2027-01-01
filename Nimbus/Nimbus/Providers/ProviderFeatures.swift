import RcloneKit

/// What a cloud provider adds to the app. General code asks the provider and
/// never names one.
protocol ProviderFeatures: Sendable {
    /// How the browser shows `file`, nil unless it is one of the provider's
    /// online documents.
    func serviceDocument(for file: FileItem, state: ServiceDocumentItemState) -> ServiceDocument?

    /// Export As… for those documents, on the cloud `router` resolves.
    @MainActor
    func documentExporter(transferStore: TransferStore, client: RcloneClient, router: MemberRouter) -> any DocumentExporter
}

extension MemberLeaf {
    /// The features of the provider that holds this leaf, nil when it adds none.
    var features: (any ProviderFeatures)? {
        switch backendType {
        case "drive": GoogleDrive()
        default: nil
        }
    }
}
