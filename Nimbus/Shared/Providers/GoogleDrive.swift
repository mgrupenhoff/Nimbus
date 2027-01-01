import Foundation


/// Its service documents are Google's: Docs, Sheets, Slides, Forms and so on.
struct GoogleDrive: CloudProvider {
    /// Drive returns MD5 with every listing anyway.
    let hashTypes = MemberLeaf.md5
    let holdsServiceDocuments = true

    /// A document exported as a link has a size. An uploaded `.webloc`, `.url`,
    /// `.desktop` or `.link.html` has the same MIME type (from Go's table), but
    /// also an MD5, which a Google document never has.
    func isServiceDocument(size: Int64, mimeType: String, hashes: [String: String]?, md5Requested: Bool) -> Bool {
        if size < 0 { return true }
        guard md5Requested, ServiceDocumentPolicy.isLinkMimeType(mimeType) else { return false }
        let hasMD5 = hashes?.contains {
            $0.key.caseInsensitiveCompare("md5") == .orderedSame && !$0.value.isEmpty
        } ?? false
        return !hasMD5
    }

    /// The Google web app for a document with a valid file ID, by its MIME
    /// type. Ambiguous exports (including `text/plain`, which Slides also
    /// exports), Drawings, Forms, Sites, link exports and unknown types open in
    /// Google Drive.
    func openKind(mimeType: String, fileID: String?) -> ServiceOpenKind? {
        guard ServiceOpenKind.actualID(from: fileID) != nil else { return nil }
        return switch ServiceDocumentPolicy.normalizedMimeType(mimeType) {
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
             "application/vnd.oasis.opendocument.text",
             "application/rtf",
             "text/rtf",
             "text/markdown",
             "application/epub+zip":
            .googleDocs
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
             "application/vnd.oasis.opendocument.spreadsheet",
             "text/csv",
             "text/tab-separated-values":
            .googleSheets
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation",
             "application/vnd.oasis.opendocument.presentation":
            .googleSlides
        default:
            .googleDrive
        }
    }
}
