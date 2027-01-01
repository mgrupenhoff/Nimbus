import AppKit

/// The save panel of Export As…: the file name, where to save it, and a
/// pop-up of the formats the service offers for the document.
@MainActor
enum ExportSavePanel {
    /// Asks for a format and a file on this Mac; nil when the user cancels.
    /// Shown as a sheet on `window` while it is on screen with no other sheet,
    /// else modally.
    static func run(prepared: PreparedExport, window: NSWindow?) async -> (ExportFormat, URL)? {
        let title = prepared.title
        let panel = NSSavePanel()
        panel.message = String(
            localized: "Export “\(title)” as a file.",
            comment: "Message of the panel that asks where to save a Google document as a file. The placeholder is the document's name.")
        panel.prompt = String(localized: "Export", comment: "Button of the panel that saves a Google document as a file. A verb.")
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.nameFieldStringValue = prepared.initial.fileName(title: title)

        let picker = FormatPicker(formats: prepared.formats, initial: prepared.initial, panel: panel)
        panel.accessoryView = picker.view

        let response: NSApplication.ModalResponse
        if let window, window.isVisible, window.attachedSheet == nil {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = panel.runModal()
        }
        guard response == .OK, let url = panel.url else { return nil }
        return (picker.selected, url)
    }

    /// The "Format:" row under the save panel. Changing the format swaps the
    /// extension in the name field.
    @MainActor
    private final class FormatPicker: NSObject {
        let view: NSView
        private let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        private let formats: [ExportFormat]
        private weak var panel: NSSavePanel?
        private(set) var selected: ExportFormat

        init(formats: [ExportFormat], initial: ExportFormat, panel: NSSavePanel) {
            self.formats = formats
            self.panel = panel
            self.selected = initial
            let label = NSTextField(labelWithString: String(
                localized: "Format:", comment: "Label of the pop-up in the Export As… panel that picks the file format."))
            popUp.addItems(withTitles: formats.map(\.label))
            popUp.selectItem(at: formats.firstIndex(of: initial) ?? 0)
            let stack = NSStackView(views: [label, popUp])
            stack.orientation = .horizontal
            stack.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
            stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
            view = stack
            super.init()
            popUp.target = self
            popUp.action = #selector(formatChanged)
        }

        @objc private func formatChanged() {
            let index = popUp.indexOfSelectedItem
            guard formats.indices.contains(index), let panel else { return }
            let next = formats[index]
            panel.nameFieldStringValue = ExportFormat.renamed(panel.nameFieldStringValue, from: selected, to: next)
            selected = next
        }
    }
}
