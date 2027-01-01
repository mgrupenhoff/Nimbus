import RcloneKit

/// What a `CloudProvider` adds to the app only. A provider that adds nothing
/// doesn't adopt it.
protocol ProviderFeatures: CloudProvider {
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
        CloudProviders.provider(forType: backendType) as? any ProviderFeatures
    }
}
