import AppKit
import SwiftUI

// MARK: - v0.8 预览栏里的代码着色和 Markdown（预览 / 编辑）
// 读文件和着色放在后台；界面只在选中项变化时做一次，没有定时器。

struct CodePane: View {
    let url: URL
    let language: CodeLanguage
    let stamp: String
    @Environment(\.colorScheme) private var scheme
    @State private var doc = SyntaxDocument.empty
    @State private var rendered = NSAttributedString(string: "")

    var body: some View {
        Group {
            if doc.binary {
                QLView(url: url, stamp: stamp)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        Text(language.title).font(.caption.weight(.semibold))
                        if !doc.note.isEmpty {
                            Text(doc.note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                    .padding(.bottom, 4)
                    TextCanvas(attributed: rendered, editable: false, identifier: "code-preview")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
        .task(id: url.path + "|" + stamp) { await load() }
        .onChange(of: scheme) { _ in rendered = SyntaxHighlight.render(doc) }
    }

    func load() async {
        let u = url, lang = language
        let loaded = await Task.detached(priority: .userInitiated) { SyntaxHighlight.load(u, language: lang) }.value
        if Task.isCancelled { return }
        doc = loaded
        rendered = SyntaxHighlight.render(loaded)
    }
}

final class MDSession: ObservableObject {
    let url: URL
    @Published var editing = false
    @Published var rendered = NSAttributedString(string: "")
    @Published var ready = false
    @Published var canEdit = false
    @Published var limitNote = ""
    @Published var errorNote = ""
    var text = ""
    var dirty = false
    var baseline = Data()

    init(url: URL) { self.url = url }

    var caption: String {
        if !errorNote.isEmpty { return errorNote }
        if !limitNote.isEmpty { return limitNote }
        if editing { return FBString.t("正在编辑这个文件。⌘S 存储，或切回「预览」。", "Editing this file. ⌘S saves, or switch back to Preview.") }
        return FBString.t("预览排版。切到「编辑」可直接改这个文件。", "Rendered preview. Switch to Edit to change this file.")
    }

    func render() {
        let cap = TextPreview.markdownRenderCap
        let src: String
        if let data = text.data(using: .utf8), data.count > cap {
            var slice = data.prefix(cap)
            while !slice.isEmpty && String(data: slice, encoding: .utf8) == nil { slice = slice.dropLast() }
            src = String(data: slice, encoding: .utf8) ?? ""
            if limitNote.isEmpty {
                limitNote = FBString.t("只排版前 \(cap / 1024) KB。", "Only the first \(cap / 1024) KB are rendered.")
            }
        } else {
            src = text
        }
        rendered = MarkdownDoc.render(src)
    }

    @discardableResult func save(_ app: AppState) -> Bool {
        guard ready, dirty, canEdit else { return true }
        do {
            let data = Data(text.utf8)
            if data == baseline { dirty = false; errorNote = ""; return true }
            try data.write(to: url, options: .atomic)
            let previous = baseline
            baseline = data
            dirty = false
            errorNote = ""
            app.recordUndo(.rewritten(url, previous, data))
            return true
        } catch {
            errorNote = error.localizedDescription
            return false
        }
    }
}

struct MarkdownPane: View {
    @EnvironmentObject var app: AppState
    @StateObject private var session: MDSession
    let stamp: String

    init(url: URL, stamp: String) {
        self.stamp = stamp
        _session = StateObject(wrappedValue: MDSession(url: url))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ModeSwitch(editing: $session.editing, canEdit: session.ready && session.canEdit)
                    .frame(width: 168, height: 22)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            Text(session.caption)
                .font(.caption)
                .foregroundStyle(session.errorNote.isEmpty ? .secondary : Color(nsColor: .systemRed))
                .lineLimit(2)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            if session.editing {
                TextCanvas(plain: session.text, editable: true, identifier: "md-editor", onEdit: { session.text = $0; session.dirty = true }, onSave: { _ = session.save(app) })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextCanvas(attributed: session.rendered, editable: false, identifier: "md-preview")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: session.url.path) { await reload() }
        .onChange(of: stamp) { _ in if !session.dirty { Task { await reload() } } }
        .onChange(of: session.editing) { editing in
            if editing { return }
            if session.save(app) { session.render() }
            else { session.editing = true }
        }
        .onDisappear { _ = session.save(app) }
    }

    func reload() async {
        let u = session.url
        let loaded = await Task.detached(priority: .userInitiated) {
            TextPreview.load(u, maxBytes: TextPreview.markdownEditCap, allowEdit: true)
        }.value
        if Task.isCancelled || session.dirty { return }
        session.text = loaded.text
        session.baseline = loaded.bytes
        session.canEdit = loaded.canEdit
        session.limitNote = loaded.note
        session.errorNote = ""
        session.ready = true
        session.render()
    }
}

struct ModeSwitch: NSViewRepresentable {
    @Binding var editing: Bool
    var canEdit: Bool

    func makeCoordinator() -> Coord { Coord(self) }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let s = NSSegmentedControl(labels: [FBString.t("预览", "Preview"), FBString.t("编辑", "Edit")], trackingMode: .selectOne, target: context.coordinator, action: #selector(Coord.changed(_:)))
        s.segmentDistribution = .fillEqually
        s.setAccessibilityIdentifier("md-mode")
        s.selectedSegment = editing ? 1 : 0
        s.setEnabled(canEdit, forSegment: 1)
        return s
    }
    func updateNSView(_ s: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        let want = editing ? 1 : 0
        if s.selectedSegment != want { s.selectedSegment = want }
        s.setEnabled(canEdit, forSegment: 1)
        if s.label(forSegment: 0) != FBString.t("预览", "Preview") {
            s.setLabel(FBString.t("预览", "Preview"), forSegment: 0)
            s.setLabel(FBString.t("编辑", "Edit"), forSegment: 1)
        }
    }
    final class Coord: NSObject {
        var parent: ModeSwitch
        init(_ parent: ModeSwitch) { self.parent = parent }
        @objc func changed(_ s: NSSegmentedControl) {
            let edit = s.selectedSegment == 1
            if edit && !parent.canEdit { s.selectedSegment = 0; return }
            parent.editing = edit
        }
    }
}

struct TextCanvas: NSViewRepresentable {
    var attributed: NSAttributedString? = nil
    var plain: String? = nil
    var editable: Bool
    var identifier: String
    var onEdit: ((String) -> Void)? = nil
    var onSave: (() -> Void)? = nil

    func makeCoordinator() -> Coord { Coord(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.borderType = .noBorder
        let tv = MDTextView()
        tv.isEditable = editable
        tv.isSelectable = true
        tv.isRichText = !editable
        tv.allowsUndo = editable
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.enabledTextCheckingTypes = 0
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.textColor = .labelColor
        tv.insertionPointColor = .labelColor
        tv.backgroundColor = .textBackgroundColor
        tv.drawsBackground = true
        tv.textContainerInset = NSSize(width: 8, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.setAccessibilityIdentifier(identifier)
        tv.delegate = context.coordinator
        tv.onCommandS = { [weak coord = context.coordinator] in coord?.parent.onSave?() }
        if editable { tv.string = plain ?? "" }
        else if let attributed { tv.textStorage?.setAttributedString(attributed) }
        scroll.documentView = tv
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? MDTextView else { return }
        tv.isEditable = editable
        tv.onCommandS = { [weak coord = context.coordinator] in coord?.parent.onSave?() }
        if editable {
            if tv.string != (plain ?? "") && !context.coordinator.insideEdit { tv.string = plain ?? "" }
            if !context.coordinator.focused, tv.window != nil {
                context.coordinator.focused = true
                tv.window?.makeFirstResponder(tv)
            }
        } else if let attributed, tv.attributedString() != attributed {
            tv.textStorage?.setAttributedString(attributed)
        }
        let width = scroll.contentSize.width
        if width > 1 { tv.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude) }
    }
    final class Coord: NSObject, NSTextViewDelegate {
        var parent: TextCanvas
        var focused = false
        var insideEdit = false
        init(_ parent: TextCanvas) { self.parent = parent }
        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView, parent.editable else { return }
            insideEdit = true
            parent.onEdit?(tv.string)
            insideEdit = false
        }
    }
}

final class MDTextView: NSTextView {
    var onCommandS: (() -> Void)?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "s" {
            onCommandS?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
