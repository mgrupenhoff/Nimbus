import FileProvider
import Foundation
import RcloneKit

/// One classification and rename/move policy for cloud-native service
/// documents, shared across the File Provider extension and the app. What
/// counts as one is the provider's to say (`CloudProvider`).
enum ServiceDocumentPolicy {
    /// Normalizes a MIME type: strips parameters from the first `;`, trims
    /// whitespace, and lowercases. Every consumer uses this one definition.
    static func normalizedMimeType(_ raw: String) -> String {
        let base = if let semi = raw.firstIndex(of: ";") {
            raw[..<semi]
        } else {
            raw[...]
        }
        return base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// True for rclone's link-format exports (`application/x-link-*`).
    static func isLinkMimeType(_ raw: String) -> Bool {
        normalizedMimeType(raw).hasPrefix("application/x-link-")
    }

    /// True only for backends that can hold service documents, or that have not
    /// yet resolved to a specific leaf backend.
    static func canHoldServiceDocuments(backendType: String?) -> Bool {
        CloudProviders.provider(forType: backendType).holdsServiceDocuments
    }

    /// Whether `backendType` is a backend a service document can be deleted on:
    /// resolved, with no override missing. An unresolved backend (`nil`, an
    /// unrouted combine) had no Finder overrides applied, so nothing may be
    /// deleted there.
    static func canDeleteServiceDocuments(backendType: String?) -> Bool {
        backendType != nil && backendType != "combine"
    }

    /// The single rule deciding whether an item is a service document: never a
    /// folder, else what the backend's provider says (`CloudProvider`).
    static func isServiceDocument(
        isDir: Bool,
        size: Int64,
        mimeType: String,
        hashes: [String: String]?,
        md5Requested: Bool,
        backendType: String?
    ) -> Bool {
        !isDir && CloudProviders.provider(forType: backendType)
            .isServiceDocument(size: size, mimeType: mimeType, hashes: hashes, md5Requested: md5Requested)
    }

    /// True iff both leaves resolved to the same canonical backend config
    /// (`identity != nil` and equal). Aliases over the same remote share an
    /// identity; different parameters (e.g. `shared_with_me=true`) or any
    /// unresolved leaf return `false` (conservative: never move a service
    /// document across members or onto an unknown target).
    static func isSameMember(_ source: MemberLeaf, _ destination: MemberLeaf) -> Bool {
        guard let src = source.identity, let dst = destination.identity else {
            return false
        }
        return src == dst
    }

    /// The export suffix that a service document rename must preserve.
    ///
    /// - `application/vnd.google-apps.*` (`show_all_gdocs`, no export
    ///   extension): `""` so titles like `Q1.2026` can be renamed freely.
    /// - `application/x-link-html`: `".link.html"`.
    /// - Anything else: the trailing `".<ext>"` of `filename`, or `""` if none.
    static func requiredSuffix(filename: String, mimeType: String) -> String {
        let normalized = normalizedMimeType(mimeType)
        if normalized.hasPrefix("application/vnd.google-apps.") {
            return ""
        }
        if normalized == "application/x-link-html" {
            return ".link.html"
        }
        if let dot = filename.lastIndex(of: "."),
           dot > filename.startIndex,
           dot < filename.index(before: filename.endIndex),
           !filename[filename.index(after: dot)...].contains(" ") {
            return String(filename[dot...])
        }
        return ""
    }

    /// Whether renaming a service document from `currentName` to `newName`
    /// keeps its export suffix intact (so rclone renames server-side instead
    /// of falling back to copy+delete).
    ///
    /// Allowed iff `newName` is non-empty and either the required suffix is
    /// empty or `newName` ends with it case-sensitively with a non-empty stem.
    static func allowsRename(from currentName: String, to newName: String, mimeType: String) -> Bool {
        guard !newName.isEmpty else { return false }
        let suffix = requiredSuffix(filename: currentName, mimeType: mimeType)
        if suffix.isEmpty { return true }
        return newName.hasSuffix(suffix) && newName.count > suffix.count
    }
}

/// Pure projection of a `FileItem` or `SyncedItemRecord` into the File Provider
/// item attributes that depend on service-document status. Used by
/// `FileProviderItem(from:)`, `FileProviderItem(record:)`, and
/// `SyncSnapshotStore.buildRecords` so all three stay byte-identical.
struct ServiceDocumentItemState: Equatable, Sendable {
    /// Metadata-version tag prefix for service documents. Existing tags:
    /// `ItemBadges` (`[keepState]` / `[keepState, 1]`),
    /// `FixedTopLevelPolicy.childMetadataSuffix` (`[2]`),
    /// `FixedTopLevelPolicy.shareMetadataSuffix` (`[3]`).
    static let metadataTag: UInt8 = 4

    /// Non-service-document state (e.g. root container).
    static let ordinary = ServiceDocumentItemState(
        isServiceDocument: false,
        metadataSuffix: [],
        openKind: nil
    )

    /// Service documents are read-only in Finder.
    let isServiceDocument: Bool
    let metadataSuffix: [UInt8]
    let openKind: ServiceOpenKind?

    private init(
        isServiceDocument: Bool,
        metadataSuffix: [UInt8],
        openKind: ServiceOpenKind?
    ) {
        self.isServiceDocument = isServiceDocument
        self.metadataSuffix = metadataSuffix
        self.openKind = openKind
    }

    init(file: FileItem, backendType: String?, md5Requested: Bool) {
        self.init(
            isDir: file.isDir,
            size: file.size,
            mimeType: file.mimeType,
            fileID: file.fileID,
            hashes: file.hashes,
            md5Requested: md5Requested,
            backendType: backendType
        )
    }

    init(record: SyncedItemRecord, backendType: String?) {
        // Ordinary files store `mimeType: nil` and `fileID: nil`, so a stored
        // link MIME type only appears for an already-classified service
        // document. Rebuilding with `hashes: nil` and `md5Requested: true`
        // reproduces the `FileItem` classification without storing hashes.
        self.init(
            isDir: record.isDir,
            size: record.size,
            mimeType: record.mimeType ?? "",
            fileID: record.fileID,
            hashes: nil,
            md5Requested: true,
            backendType: backendType
        )
    }

    private init(
        isDir: Bool,
        size: Int64,
        mimeType: String,
        fileID: String?,
        hashes: [String: String]?,
        md5Requested: Bool,
        backendType: String?
    ) {
        let isServiceDoc = ServiceDocumentPolicy.isServiceDocument(
            isDir: isDir,
            size: size,
            mimeType: mimeType,
            hashes: hashes,
            md5Requested: md5Requested,
            backendType: backendType
        )
        self.isServiceDocument = isServiceDoc
        if isServiceDoc {
            let kind = CloudProviders.provider(forType: backendType).openKind(mimeType: mimeType, fileID: fileID)
            self.openKind = kind
            self.metadataSuffix = [Self.metadataTag, ServiceOpenKind.tagByte(for: kind)]
        } else {
            self.openKind = nil
            self.metadataSuffix = []
        }
    }

    /// Capabilities for a non-directory file with this state.
    var fileCapabilities: NSFileProviderItemCapabilities {
        isServiceDocument
            ? [.allowsReading, .allowsRenaming]
            : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting]
    }

    /// File-system flags for a non-root item with this state.
    var fileSystemFlags: NSFileProviderFileSystemFlags {
        isServiceDocument ? [.userReadable] : [.userReadable, .userWritable]
    }

    /// Optional `userInfo` entry for `serviceKind`, set only when eligible.
    var userInfoServiceKind: String? {
        openKind?.rawValue
    }

    /// Optional fields to persist on `SyncedItemRecord` (non-nil ONLY for
    /// service documents so ordinary files add no snapshot bloat).
    func recordFields(from file: FileItem) -> (mimeType: String?, fileID: String?) {
        guard isServiceDocument else { return (nil, nil) }
        let mime = file.mimeType.isEmpty ? nil : file.mimeType
        let id = (file.fileID?.isEmpty == false) ? file.fileID : nil
        return (mime, id)
    }
}

extension MemberLeaf {
    /// Whether `file`, listed or stat'd on this leaf, is a service document.
    /// `md5Requested` is whether the call that returned `file` asked for
    /// hashes, when that isn't this leaf's current answer (a listing loaded
    /// before the capabilities changed).
    func isServiceDocument(_ file: FileItem, md5Requested: Bool) -> Bool {
        ServiceDocumentPolicy.isServiceDocument(
            isDir: file.isDir,
            size: file.size,
            mimeType: file.mimeType,
            hashes: file.hashes,
            md5Requested: md5Requested,
            backendType: backendType
        )
    }

    /// Whether `file` is a service document, by what this leaf's listings ask for now.
    func isServiceDocument(_ file: FileItem) -> Bool {
        isServiceDocument(file, md5Requested: requestsMD5)
    }

    /// Whether `file` is a service document exported as a link
    /// (`application/x-link-*` with no MD5), which downloads need told apart
    /// from the document's content export.
    func isLinkExport(_ file: FileItem) -> Bool {
        isServiceDocument(file) && ServiceDocumentPolicy.isLinkMimeType(file.mimeType)
    }
}
