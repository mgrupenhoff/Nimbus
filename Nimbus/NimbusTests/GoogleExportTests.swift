import Testing
@testable import Nimbus

@Suite("Google export")
struct GoogleExportTests {
    @Test func kindsFromNativeMime() {
        #expect(GoogleExport.Kind(nativeMimeType: "application/vnd.google-apps.document") == .docs)
        #expect(GoogleExport.Kind(nativeMimeType: "application/vnd.google-apps.spreadsheet") == .sheets)
        #expect(GoogleExport.Kind(nativeMimeType: "application/vnd.google-apps.presentation") == .slides)
        #expect(GoogleExport.Kind(nativeMimeType: "application/vnd.google-apps.drawing") == .drawings)
        #expect(GoogleExport.Kind(nativeMimeType: "application/vnd.google-apps.form") == nil)
        #expect(GoogleExport.Kind(nativeMimeType: "application/vnd.google-apps.script") == nil)
    }

    @Test func formatTablesInOrder() {
        func exts(_ kind: GoogleExport.Kind) -> [String] { GoogleExport.formats(for: kind).map(\.ext) }
        #expect(exts(.docs) == ["docx", "odt", "rtf", "pdf", "txt", "zip", "epub", "md"])
        #expect(exts(.sheets) == ["xlsx", "ods", "pdf", "zip", "csv", "tsv"])
        #expect(exts(.slides) == ["pptx", "odp", "pdf", "txt"])
        #expect(exts(.drawings) == ["pdf", "jpg", "png", "svg"])
    }

    @Test func everyFormatHasALabelNamingItsExtension() {
        for kind in GoogleExport.Kind.allCases {
            for format in GoogleExport.formats(for: kind) {
                #expect(format.label.contains(".\(format.ext))"))
            }
        }
    }

    @Test func initialFromConfigured() {
        #expect(GoogleExport.initialFormat(for: .docs, configured: ["pdf", "docx"]).ext == "pdf")
        #expect(GoogleExport.initialFormat(for: .docs, configured: ["xlsx"]).ext == "docx")
        #expect(GoogleExport.initialFormat(for: .drawings, configured: ["PNG"]).ext == "png")
        #expect(GoogleExport.initialFormat(for: .slides, configured: []).ext == "pptx")
        #expect(GoogleExport.initialFormat(for: .sheets, configured: []).ext == "xlsx")
        #expect(GoogleExport.initialFormat(for: .drawings, configured: []).ext == "svg")
    }

    @Test func fileNameAddsTheExtension() {
        let pdf = ExportFormat(ext: "pdf", label: "PDF (.pdf)")
        #expect(pdf.fileName(title: "Report") == "Report.pdf")
    }

    @Test func renamedSwapsOnlyTrailingExtension() {
        let docx = ExportFormat(ext: "docx", label: "")
        let pdf = ExportFormat(ext: "pdf", label: "")
        #expect(ExportFormat.renamed("Report.docx", from: docx, to: pdf) == "Report.pdf")
        #expect(ExportFormat.renamed("My.docx notes", from: docx, to: pdf) == "My.docx notes.pdf")
        #expect(ExportFormat.renamed("Report.DOCX", from: docx, to: pdf) == "Report.pdf")
    }

    @Test func renamedKeepsANameAlreadyTypedWithTheNewExtension() {
        let docx = ExportFormat(ext: "docx", label: "")
        let pdf = ExportFormat(ext: "pdf", label: "")
        #expect(ExportFormat.renamed("Report.pdf", from: docx, to: pdf) == "Report.pdf")
        #expect(ExportFormat.renamed("Report.PDF", from: docx, to: pdf) == "Report.PDF")
        #expect(ExportFormat.renamed("Report.pdf.docx", from: docx, to: pdf) == "Report.pdf.pdf")
    }
}
