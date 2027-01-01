/// What a cloud provider does its own way, for the app and the Finder
/// extension. General code asks the provider and never names one. The defaults
/// are those of a provider with nothing special.
protocol CloudProvider: Sendable {
    /// Hashes to ask rclone for with every listing (`MemberLeaf.hashTypes`).
    var hashTypes: [String] { get }

    /// Whether it can hold service documents: documents that live in the
    /// provider's own online app and have no file of their own.
    var holdsServiceDocuments: Bool { get }

    /// Whether a file with these listed values is a service document. Without
    /// `md5Requested`, a missing MD5 in `hashes` says nothing.
    func isServiceDocument(size: Int64, mimeType: String, hashes: [String: String]?, md5Requested: Bool) -> Bool

    /// What opens a service document on the web, nil when nothing does.
    func openKind(mimeType: String, fileID: String?) -> ServiceOpenKind?
}

extension CloudProvider {
    var hashTypes: [String] { [] }
    var holdsServiceDocuments: Bool { false }

    /// rclone lists a document it has to export first with size -1.
    func isServiceDocument(size: Int64, mimeType: String, hashes: [String: String]?, md5Requested: Bool) -> Bool {
        holdsServiceDocuments && size < 0
    }

    func openKind(mimeType: String, fileID: String?) -> ServiceOpenKind? { nil }
}

enum CloudProviders {
    /// The provider behind rclone's backend `type` (`MemberLeaf.backendType`).
    static func provider(forType type: String?) -> any CloudProvider {
        switch type {
        case "drive": GoogleDrive()
        case "dropbox": Dropbox()
        case nil, "combine": UnresolvedProvider()
        default: PlainProvider()
        }
    }
}

/// A provider with nothing special.
private struct PlainProvider: CloudProvider {}

/// A path whose provider isn't known: it may be one with service documents.
private struct UnresolvedProvider: CloudProvider {
    let holdsServiceDocuments = true
}
