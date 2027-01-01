import Foundation

/// What Export As… offers for a Google document: which kinds can be exported,
/// and the formats of each.
enum GoogleExport {
    enum Kind: CaseIterable, Equatable, Sendable {
        case docs, sheets, slides, drawings

        /// Nil for Google documents that have no export formats (Forms, Sites, Maps, Apps Script).
        init?(nativeMimeType: String) {
            switch nativeMimeType {
            case "application/vnd.google-apps.document": self = .docs
            case "application/vnd.google-apps.spreadsheet": self = .sheets
            case "application/vnd.google-apps.presentation": self = .slides
            case "application/vnd.google-apps.drawing": self = .drawings
            default: return nil
            }
        }
    }

    static func formats(for kind: Kind) -> [ExportFormat] {
        switch kind {
        case .docs: [word, openDocumentText, richText, pdf, plainText, webPage, epub, markdown]
        case .sheets: [excel, openDocumentSpreadsheet, pdf, webPage, csv, tsv]
        case .slides: [powerPoint, openDocumentPresentation, pdf, plainText]
        case .drawings: [pdf, jpeg, png, svg]
        }
    }

    /// The first of `configured` (rclone's export formats, any case) that `kind`
    /// offers, else the kind's Office-style default.
    static func initialFormat(for kind: Kind, configured: [String]) -> ExportFormat {
        let offered = formats(for: kind)
        for ext in configured.map({ $0.lowercased() }) {
            if let format = offered.first(where: { $0.ext == ext }) { return format }
        }
        return defaultFormat(for: kind)
    }

    private static func defaultFormat(for kind: Kind) -> ExportFormat {
        switch kind {
        case .docs: word
        case .sheets: excel
        case .slides: powerPoint
        case .drawings: svg
        }
    }

    // MARK: - Formats

    private static let word = ExportFormat(
        ext: "docx",
        label: String(localized: "Word (.docx)", comment: "A file format in the Export As… menu. The product name is usually left as is."))

    private static let openDocumentText = ExportFormat(
        ext: "odt",
        label: String(localized: "OpenDocument Text (.odt)", comment: "A file format in the Export As… menu. The product name is usually left as is."))

    private static let richText = ExportFormat(
        ext: "rtf",
        label: String(localized: "Rich Text (.rtf)", comment: "A file format in the Export As… menu."))

    private static let pdf = ExportFormat(
        ext: "pdf",
        label: String(localized: "PDF (.pdf)", comment: "A file format in the Export As… menu."))

    private static let plainText = ExportFormat(
        ext: "txt",
        label: String(localized: "Plain Text (.txt)", comment: "A file format in the Export As… menu."))

    private static let webPage = ExportFormat(
        ext: "zip",
        label: String(localized: "Web Page (.zip)", comment: "A file format in the Export As… menu."))

    private static let epub = ExportFormat(
        ext: "epub",
        label: String(localized: "EPUB (.epub)", comment: "A file format in the Export As… menu."))

    private static let markdown = ExportFormat(
        ext: "md",
        label: String(localized: "Markdown (.md)", comment: "A file format in the Export As… menu."))

    private static let excel = ExportFormat(
        ext: "xlsx",
        label: String(localized: "Excel (.xlsx)", comment: "A file format in the Export As… menu. The product name is usually left as is."))

    private static let openDocumentSpreadsheet = ExportFormat(
        ext: "ods",
        label: String(localized: "OpenDocument Spreadsheet (.ods)", comment: "A file format in the Export As… menu. The product name is usually left as is."))

    private static let csv = ExportFormat(
        ext: "csv",
        label: String(localized: "CSV, First Sheet (.csv)", comment: "A file format in the Export As… menu. Only the first sheet is exported."))

    private static let tsv = ExportFormat(
        ext: "tsv",
        label: String(localized: "TSV, First Sheet (.tsv)", comment: "A file format in the Export As… menu. Only the first sheet is exported."))

    private static let powerPoint = ExportFormat(
        ext: "pptx",
        label: String(localized: "PowerPoint (.pptx)", comment: "A file format in the Export As… menu. The product name is usually left as is."))

    private static let openDocumentPresentation = ExportFormat(
        ext: "odp",
        label: String(localized: "OpenDocument Presentation (.odp)", comment: "A file format in the Export As… menu. The product name is usually left as is."))

    private static let jpeg = ExportFormat(
        ext: "jpg",
        label: String(localized: "JPEG (.jpg)", comment: "A file format in the Export As… menu."))

    private static let png = ExportFormat(
        ext: "png",
        label: String(localized: "PNG (.png)", comment: "A file format in the Export As… menu."))

    private static let svg = ExportFormat(
        ext: "svg",
        label: String(localized: "SVG (.svg)", comment: "A file format in the Export As… menu."))
}
