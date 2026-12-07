import AppKit
import SwiftUI

extension Notification.Name { static let notepadFormat = Notification.Name("MeetingNotes.format") }

final class MarkdownTextView: NSTextView {
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), let key = event.charactersIgnoringModifiers {
            if key == "b" { wrap(prefix: "**", suffix: "**"); return }
            if key == "i" { wrap(prefix: "_", suffix: "_"); return }
        }
        super.keyDown(with: event)
    }

    func wrap(prefix: String, suffix: String = "") {
        let range = selectedRange()
        let selected = (string as NSString).substring(with: range)
        insertText(prefix + selected + suffix, replacementRange: range)
        if selected.isEmpty { setSelectedRange(NSRange(location: range.location + (prefix as NSString).length, length: 0)) }
    }
}

struct Notepad: NSViewRepresentable {
    @Binding var text: String
    let noteID: String
    var readOnly = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let editor = MarkdownTextView(frame: .zero)
        editor.isRichText = false
        editor.isEditable = !readOnly
        editor.isSelectable = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: 17)
        editor.textColor = .labelColor
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 24, height: 20)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.minSize = NSSize(width: 0, height: 0)
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 7
        editor.defaultParagraphStyle = paragraph
        editor.string = text
        editor.delegate = context.coordinator
        scroll.documentView = editor
        context.coordinator.editor = editor
        context.coordinator.observe()
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = nsView.documentView as? MarkdownTextView else { return }
        if editor.string != text {
            let range = editor.selectedRange()
            editor.string = text
            let length = (text as NSString).length
            editor.setSelectedRange(NSRange(location: min(range.location, length), length: 0))
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: Notepad
        weak var editor: MarkdownTextView?
        var observer: NSObjectProtocol?
        init(_ parent: Notepad) { self.parent = parent }
        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
        func textDidChange(_ notification: Notification) {
            if let editor { parent.text = editor.string }
        }
        func observe() {
            observer = NotificationCenter.default.addObserver(forName: .notepadFormat, object: nil, queue: .main) { [weak self] notification in
                guard let self, notification.userInfo?["id"] as? String == self.parent.noteID,
                      let style = notification.userInfo?["style"] as? String else { return }
                self.editor?.window?.makeFirstResponder(self.editor)
                switch style {
                case "bold": self.editor?.wrap(prefix: "**", suffix: "**")
                case "heading": self.editor?.wrap(prefix: "\n## ")
                case "list": self.editor?.wrap(prefix: "\n- ")
                case "check": self.editor?.wrap(prefix: "\n- [ ] ")
                case "time": self.editor?.wrap(prefix: "\n[" + Date().formatted(date: .omitted, time: .shortened) + "] ")
                default: break
                }
            }
        }
    }
}
