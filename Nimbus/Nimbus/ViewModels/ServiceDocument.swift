import AppKit
import Foundation
import RcloneKit

/// How the browser shows one online service document: the way rclone lists it is
/// the export (`Budget 2027.xlsx`), but the item is a document in a cloud
/// service, so it shows its bare name, a service kind and a symbol icon. Only
/// what is shown changes: transfers and paths keep the listed name.
///
/// An item is shown this way exactly when the browser opens it in the service
/// (`ServiceDocumentItemState.openTarget(fileID:)`), so the two never disagree.
struct ServiceDocument: Equatable, Sendable {
    /// The SF Symbol name and tint color used to represent a service document.
    struct Symbol: Hashable, Sendable {
        let systemName: String
        let color: NSColor
    }

    let target: ServiceOpenTarget
    /// The listed name without its export suffix.
    let name: String
    /// The export suffix rclone adds to the document's title.
    let suffix: String
    /// What the document is called in the inspector's Kind row.
    let kindLabel: String
    let symbol: Symbol
    /// Whether Export As… applies to this document.
    let offersExport: Bool
    /// The name Finder gives this document in a `.links` location
    /// (`"<title>.webloc"`), or `nil` when the service has no link format or
    /// the listed name lacks the export suffix its MIME type expects.
    let linkName: String?

    /// How `file`, as listed on the cloud `router` resolves, is shown: nil
    /// unless the leaf backend that holds it is a service whose documents the
    /// browser shows (`ProviderFeatures`).
    static func resolve(_ file: FileItem, router: MemberRouter, md5Requested: Bool) -> ServiceDocument? {
        let leaf = router.routing(file.path).leaf
        let state = ServiceDocumentItemState(file: file, backendType: leaf.backendType, md5Requested: md5Requested)
        return leaf.features?.serviceDocument(for: file, state: state)
    }

    /// The file name that renaming the document to `typed` gives: the export
    /// suffix is put back, as rclone needs it. A document title may contain
    /// dots, so what was typed is kept whole. Nil for an empty name.
    func fileName(forTyped typed: String) -> String? {
        typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : typed + suffix
    }
}

extension FileItem {
    /// The name the browser shows: `document`'s bare name for a service
    /// document, else `name`. Paths and transfers keep `name`.
    func displayName(_ document: ServiceDocument?) -> String {
        document?.name ?? name
    }
}

extension ServiceDocumentItemState {
    /// Where the document opens on the web, nil without an open kind or a valid file ID.
    func openTarget(fileID: String?) -> ServiceOpenTarget? {
        openKind.flatMap { ServiceOpenTarget(kind: $0, fileID: fileID) }
    }
}
