import Foundation

/// Which web app opens a service document, if its provider says so
/// (`CloudProvider.openKind`). The File Provider extension sets it as a
/// `userInfo` value and a tag byte in `metadataVersion`.
enum ServiceOpenKind: String, CaseIterable, Equatable, Sendable {
    case googleDocs
    case googleSheets
    case googleSlides
    case googleDrive

    /// Key in `FileProviderItem.userInfo` when a document is eligible.
    static let userInfoKey = "serviceKind"

    /// Tag byte used in `metadataVersion` when a service document has no open
    /// kind.
    static let noKindTagByte: UInt8 = 0

    /// Distinct byte per kind for `ServiceDocumentItemState.metadataSuffix`.
    var tagByte: UInt8 {
        switch self {
        case .googleDocs: 1
        case .googleSheets: 2
        case .googleSlides: 3
        case .googleDrive: 4
        }
    }

    static func tagByte(for kind: ServiceOpenKind?) -> UInt8 {
        kind?.tagByte ?? noKindTagByte
    }

    /// Extracts and validates the target Drive file ID from rclone's `ID`.
    /// Drive shortcuts carry `"<target>\t<shortcut>"`; only the target before
    /// the first tab is kept, and it must match `[A-Za-z0-9_-]+`.
    static func actualID(from fileID: String?) -> String? {
        guard let fileID, !fileID.isEmpty else { return nil }
        let prefix = fileID.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? ""
        guard !prefix.isEmpty, prefix.allSatisfy(isValidIDCharacter) else { return nil }
        return prefix
    }

    private static func isValidIDCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (ascii >= 65 && ascii <= 90)
            || (ascii >= 97 && ascii <= 122)
            || (ascii >= 48 && ascii <= 57)
            || ascii == 95
            || ascii == 45
    }
}
