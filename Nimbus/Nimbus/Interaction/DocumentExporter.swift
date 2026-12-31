import Foundation
import RcloneKit

/// A file format an online document can be saved in.
struct ExportFormat: Equatable, Sendable {
    let ext: String
    let label: String

    func fileName(title: String) -> String {
        "\(title).\(ext)"
    }

    /// `current` with a trailing `.<old.ext>` swapped for `.<new.ext>`; a name
    /// that already ends in `.<new.ext>` is kept, and any other gets it
    /// appended.
    static func renamed(_ current: String, from old: ExportFormat, to new: ExportFormat) -> String {
        func stem(dropping format: ExportFormat) -> String? {
            let suffix = ".\(format.ext)"
            guard current.range(of: suffix, options: [.caseInsensitive, .backwards, .anchored]) != nil else { return nil }
            return String(current.dropLast(suffix.count))
        }
        if let stem = stem(dropping: old) { return new.fileName(title: stem) }
        return stem(dropping: new) == nil ? new.fileName(title: current) : current
    }
}

/// A document that was checked for its export: what the save panel shows, and
/// which document to save.
struct PreparedExport: Equatable {
    let formats: [ExportFormat]
    let initial: ExportFormat
    let title: String
    /// The document's listed path.
    let path: String
    /// The service's own ID of the document.
    let fileID: String
}

/// Saves one service's online documents as files on this Mac: `prepare` checks
/// the document before the save panel, `export` starts the transfer.
@MainActor
protocol DocumentExporter {
    func prepare(file: FileItem, document: ServiceDocument) async throws -> PreparedExport

    /// Starts writing `prepared` as `format` at `destination` and returns the
    /// job's id.
    @discardableResult
    func export(_ prepared: PreparedExport, as format: ExportFormat, to destination: URL) async throws -> Int
}
