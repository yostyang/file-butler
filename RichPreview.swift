import SwiftUI
import AppKit
import Foundation

// MARK: - v0.8 富预览：代码/配置语法高亮、Markdown 排版与编辑切换、CSV 表格预览、ZIP 免解压查看

enum RichPreviewKind: Equatable {
    case markdown
    case csv(Character)
    case zip
    case code(String)

    static let codeExts: [String: String] = [
        "swift": "swift", "py": "python", "js": "javascript", "mjs": "javascript", "cjs": "javascript",
        "jsx": "javascript", "ts": "typescript", "tsx": "typescript", "json": "json", "jsonc": "json",
        "yaml": "yaml", "yml": "yaml", "toml": "toml", "ini": "ini", "conf": "conf", "cfg": "conf",
        "sh": "shell", "zsh": "shell", "bash": "shell", "fish": "shell",
        "c": "c", "h": "c", "cc": "cpp", "cpp": "cpp", "cxx": "cpp", "hpp": "cpp", "m": "objc", "mm": "objc",
        "go": "go", "rs": "rust", "java": "java", "kt": "kotlin", "kts": "kotlin",
        "rb": "ruby", "php": "php", "sql": "sql", "css": "css", "scss": "css", "less": "css",
        "html": "html", "htm": "html", "xml": "xml", "plist": "xml", "svg": "xml",
        "env": "env", "gitignore": "env", "dockerignore": "env", "editorconfig": "ini", "properties": "ini",
        "gradle": "groovy", "lua": "lua", "r": "r", "dart": "dart"
    ]
    static let codeNames: [String: String] = [
        "makefile": "shell", "dockerfile": "shell", "podfile": "ruby", "gemfile": "ruby",
        "vagrantfile": "ruby", "cmakelists.txt": "conf", ".zshrc": "shell", ".bashrc": "shell",
        ".bash_profile": "shell", ".zprofile": "shell", ".gitconfig": "ini", ".gitignore": "env", ".env": "env"
    ]

    static func detect(_ u: URL) -> RichPreviewKind? {
        let name = u.lastPathComponent.lowercased()
        let ext = u.pathExtension.lowercased()
        if ext == "md" || ext == "markdown" || ext == "mdown" { return .markdown }
        if ext == "csv" { return .csv(",") }
        if ext == "tsv" { return .csv("\t") }
        if ext == "zip" { return .zip }
        if let l = codeExts[ext] { return .code(l) }
        if let l = codeNames[name] { return .code(l) }
        return nil
    }
}

/// 读取文本预览内容（默认上限 128 KB，避免打开几百 MB 日志/JSON 拖慢内存与主线程）
func readTextPreview(_ u: URL, maxBytes: Int = 128 * 1024) -> (text: String, truncated: Bool)? {
    guard let fh = try? FileHandle(forReadingFrom: u) else { return nil }
    defer { try? fh.close() }
    let data = fh.readData(ofLength: maxBytes + 1)
    let truncated = data.count > maxBytes
    let slice = truncated ? data.prefix(maxBytes) : data
    if let s = String(data: slice, encoding: .utf8) { return (s, truncated) }
    if let s = String(data: slice, encoding: .utf16) { return (s, truncated) }
    if let s = String(data: slice, encoding: .isoLatin1) { return (s, truncated) }
    return nil
}

// MARK: - 轻量词法高亮（纯 Swift，零依赖，自适应深浅色）
enum CodeHighlighter {
    static let keywords: Set<String> = [
        "func", "let", "var", "struct", "class", "enum", "protocol", "extension", "import", "return",
        "if", "else", "switch", "case", "default", "for", "while", "repeat", "guard", "defer", "break",
        "continue", "in", "where", "try", "catch", "throw", "throws", "async", "await", "actor",
        "public", "private", "fileprivate", "internal", "static", "final", "override", "mutating",
        "init", "deinit", "self", "Self", "super", "nil", "true", "false", "as", "is", "typealias",
        "def", "from", "elif", "pass", "lambda", "with", "yield", "None", "True", "False", "and", "or", "not",
        "const", "function", "export", "new", "this", "typeof", "interface", "type", "null", "undefined",
        "package", "chan", "go", "select", "range", "map", "fn", "pub", "mod", "use", "impl", "trait", "match",
        "SELECT", "FROM", "WHERE", "INSERT", "INTO", "UPDATE", "DELETE", "JOIN", "LEFT", "RIGHT", "ORDER", "BY", "GROUP", "LIMIT",
        "echo", "fi", "then", "done", "esac", "local", "set"
    ]

    static func highlight(_ text: String, lang: String) -> NSAttributedString {
        let baseFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let boldFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        let out = NSMutableAttributedString(string: text, attributes: [
            .font: baseFont,
            .foregroundColor: NSColor.labelColor
        ])
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard full.length > 0 else { return out }

        func paint(_ pattern: String, options: NSRegularExpression.Options = [], color: NSColor, font: NSFont? = nil, group: Int = 0) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            re.enumerateMatches(in: text, options: [], range: full) { m, _, _ in
                guard let m = m, m.numberOfRanges > group else { return }
                let r = m.range(at: group)
                guard r.location != NSNotFound, r.length > 0 else { return }
                out.addAttribute(.foregroundColor, value: color, range: r)
                if let f = font { out.addAttribute(.font, value: f, range: r) }
            }
        }

        // 数字
        paint("\\b(0x[0-9a-fA-F]+|\\d+(\\.\\d+)?)\\b", color: .systemBlue)
        // 关键字
        if lang != "json" && lang != "env" && lang != "ini" {
            guard let wordRe = try? NSRegularExpression(pattern: "\\b[A-Za-z_][A-Za-z0-9_]*\\b") else { return out }
            wordRe.enumerateMatches(in: text, options: [], range: full) { m, _, _ in
                guard let r = m?.range, r.length > 0 else { return }
                let w = ns.substring(with: r)
                if keywords.contains(w) {
                    out.addAttributes([.foregroundColor: NSColor.systemPink, .font: boldFont], range: r)
                } else if w.first?.isUppercase == true && w.count > 1 && w != w.uppercased() {
                    out.addAttribute(.foregroundColor, value: NSColor.systemTeal, range: r)
                }
            }
        }
        // JSON / YAML / INI 键名
        if lang == "json" {
            paint("\"([^\"]+)\"\\s*:", color: .systemTeal, group: 1)
            paint("\\b(true|false|null)\\b", color: .systemPink, font: boldFont)
        } else if lang == "yaml" || lang == "toml" || lang == "ini" || lang == "env" || lang == "conf" {
            paint("^\\s*([A-Za-z0-9_.-]+)\\s*[:=]", options: [.anchorsMatchLines], color: .systemTeal, group: 1)
        }
        // 字符串
        paint("\"(?:\\\\.|[^\"\\\\\\n])*\"", color: .systemOrange)
        paint("'(?:\\\\.|[^'\\\\\\n])*'", color: .systemOrange)
        // 注释（最后着色，覆盖注释内部的关键字/字符串）
        if lang == "python" || lang == "shell" || lang == "yaml" || lang == "toml" || lang == "ruby" || lang == "env" || lang == "ini" || lang == "conf" {
            paint("#.*$", options: [.anchorsMatchLines], color: .secondaryLabelColor)
        }
        if lang != "python" && lang != "yaml" && lang != "env" {
            paint("//.*$", options: [.anchorsMatchLines], color: .secondaryLabelColor)
            paint("/\\*[\\s\\S]*?\\*/", color: .secondaryLabelColor)
        }
        if lang == "sql" {
            paint("--.*$", options: [.anchorsMatchLines], color: .secondaryLabelColor)
        }
        return out
    }
}

/// 原生 AppKit 只读代码视图：万行以内毫秒级滚动，支持选中复制与深浅色自适应
struct CodeTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true; sv.hasHorizontalScroller = true; sv.autohidesScrollers = true
        sv.drawsBackground = false; sv.borderType = .noBorder
        let tv = NSTextView()
        tv.isEditable = false; tv.isSelectable = true; tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.isHorizontallyResizable = true; tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        sv.documentView = tv
        tv.textStorage?.setAttributedString(attributed)
        return sv
    }
    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let tv = sv.documentView as? NSTextView else { return }
        if tv.attributedString() != attributed {
            tv.textStorage?.setAttributedString(attributed)
        }
    }
}

private struct SendableAttrString: @unchecked Sendable { let value: NSAttributedString }

struct CodePreviewView: View {
    let url: URL
    let lang: String
    let stamp: String
    @State private var raw = ""
    @State private var pretty = false
    @State private var truncated = false
    @State private var highlighted = NSAttributedString()
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(lang.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.07)))
                if truncated {
                    Text("仅显示前 128 KB").font(.system(size: 10)).foregroundStyle(.orange)
                }
                Spacer()
                if lang == "json" && !truncated {
                    Button(pretty ? "原文" : "格式化") {
                        pretty.toggle(); rebuildHighlight()
                    }.buttonStyle(.borderless).font(.system(size: 11))
                }
                Button(copied ? "已拷贝" : "拷贝") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(displayText, forType: .string)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
                }.buttonStyle(.borderless).font(.system(size: 11))
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(Color.primary.opacity(0.03))
            Divider()
            CodeTextView(attributed: highlighted)
        }
        .task(id: "\(url.path)|\(stamp)") {
            let u = url, l = lang
            let loaded = await Task.detached(priority: .userInitiated) { () -> (String, Bool, SendableAttrString) in
                guard let r = readTextPreview(u) else { return ("无法读取文件内容", false, SendableAttrString(value: NSAttributedString(string: "无法读取文件内容"))) }
                let hi = CodeHighlighter.highlight(r.text, lang: l)
                return (r.text, r.truncated, SendableAttrString(value: hi))
            }.value
            guard !Task.isCancelled else { return }
            raw = loaded.0; truncated = loaded.1; pretty = false; highlighted = loaded.2.value
        }
    }
    var displayText: String {
        guard pretty, lang == "json", let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let fmt = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: fmt, encoding: .utf8) else { return raw }
        return s
    }
    func rebuildHighlight() {
        let s = displayText, l = lang
        Task.detached(priority: .userInitiated) {
            let hi = SendableAttrString(value: CodeHighlighter.highlight(s, lang: l))
            await MainActor.run { highlighted = hi.value }
        }
    }
}

// MARK: - Markdown 排版预览与编辑切换（零 WKWebView 内存开销）
enum MDBlock: Identifiable {
    case heading(Int, String)
    case code(String)
    case quote(String)
    case bullet(String)
    case rule
    case paragraph(String)
    var id: String {
        switch self {
        case .heading(let l, let s): return "h\(l):\(s.prefix(40))"
        case .code(let s): return "c:\(s.prefix(40))"
        case .quote(let s): return "q:\(s.prefix(40))"
        case .bullet(let s): return "b:\(s.prefix(40))"
        case .rule: return "r"
        case .paragraph(let s): return "p:\(s.prefix(40))"
        }
    }
}

func parseMarkdownBlocks(_ text: String) -> [MDBlock] {
    var out: [MDBlock] = []
    let lines = text.components(separatedBy: .newlines)
    var i = 0
    while i < lines.count {
        let line = lines[i]
        let trim = line.trimmingCharacters(in: .whitespaces)
        if trim.isEmpty { i += 1; continue }
        if trim.hasPrefix("```") {
            var buf: [String] = []
            i += 1
            while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                buf.append(lines[i]); i += 1
            }
            if i < lines.count { i += 1 }
            out.append(.code(buf.joined(separator: "\n")))
            continue
        }
        if trim == "---" || trim == "***" || trim == "___" {
            out.append(.rule); i += 1; continue
        }
        if trim.hasPrefix("#") {
            let hashes = trim.prefix(while: { $0 == "#" }).count
            if hashes >= 1 && hashes <= 6 && trim.dropFirst(hashes).first == " " {
                out.append(.heading(hashes, String(trim.dropFirst(hashes + 1))))
                i += 1; continue
            }
        }
        if trim.hasPrefix("> ") {
            out.append(.quote(String(trim.dropFirst(2)))); i += 1; continue
        }
        if trim.hasPrefix("- ") || trim.hasPrefix("* ") || trim.hasPrefix("+ ") {
            out.append(.bullet(String(trim.dropFirst(2)))); i += 1; continue
        }
        var para = [line]
        i += 1
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") || t.hasPrefix("```") || t.hasPrefix("> ") || t.hasPrefix("- ") || t.hasPrefix("* ") || t == "---" { break }
            para.append(lines[i]); i += 1
        }
        out.append(.paragraph(para.joined(separator: "\n")))
    }
    return out
}

struct MarkdownPreviewView: View {
    let url: URL
    let stamp: String
    @State private var text = ""
    @State private var original = ""
    @State private var truncated = false
    @State private var editing = false
    @State private var savedHint = false
    @State private var saveError: String?

    var dirty: Bool { text != original }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Picker("", selection: $editing) {
                    Text("排版").tag(false)
                    Text("编辑").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.mini).frame(width: 96)
                Spacer()
                if savedHint {
                    Text("已保存").font(.system(size: 10.5)).foregroundStyle(.green)
                } else if let e = saveError {
                    Text(e).font(.system(size: 10.5)).foregroundStyle(.red).lineLimit(1)
                }
                if editing {
                    Button("保存") { save() }
                        .controlSize(.mini)
                        .disabled(!dirty || truncated)
                        .keyboardShortcut("s", modifiers: .command)
                }
            }
            .padding(.horizontal, 10).frame(height: 28)
            .background(Color.primary.opacity(0.03))
            Divider()
            if editing {
                if truncated {
                    Text("文件超过 128 KB，为避免截断覆盖，请用外部编辑器编辑。").font(.caption).foregroundStyle(.orange).padding(12)
                } else {
                    TextEditor(text: $text)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(6)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(parseMarkdownBlocks(text).enumerated()), id: \.offset) { _, b in
                            blockView(b)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
            }
        }
        .task(id: "\(url.path)|\(stamp)") {
            let u = url
            let loaded = await Task.detached(priority: .userInitiated) { readTextPreview(u) }.value
            guard !Task.isCancelled else { return }
            let s = loaded?.text ?? ""
            text = s; original = s; truncated = loaded?.truncated ?? false; saveError = nil
        }
    }

    @ViewBuilder func blockView(_ b: MDBlock) -> some View {
        switch b {
        case .heading(let lvl, let s):
            inlineMD(s)
                .font(.system(size: lvl == 1 ? 17 : lvl == 2 ? 15 : lvl == 3 ? 13.5 : 12.5, weight: .bold))
                .padding(.top, lvl <= 2 ? 4 : 2)
        case .code(let s):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(s).font(.system(size: 11, design: .monospaced))
                    .padding(8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        case .quote(let s):
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1).fill(accentA.opacity(0.6)).frame(width: 3)
                inlineMD(s).font(.system(size: 12)).foregroundStyle(.secondary)
            }
        case .bullet(let s):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•").foregroundStyle(.secondary)
                inlineMD(s).font(.system(size: 12))
            }
        case .rule:
            Divider().padding(.vertical, 2)
        case .paragraph(let s):
            inlineMD(s).font(.system(size: 12)).lineSpacing(2)
        }
    }

    func inlineMD(_ s: String) -> Text {
        if let a = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return Text(a)
        }
        return Text(s)
    }

    func save() {
        guard !truncated else { return }
        let tags = FileOps.readTags(url)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            if !tags.isEmpty { try? FileOps.setTags(url, tags) }
            original = text; saveError = nil; savedHint = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { savedHint = false }
        } catch {
            saveError = error.localizedDescription
        }
    }
}

// MARK: - CSV / TSV 表格预览（纯 Swift RFC 4180 解析，限制行列防大表卡顿）
func parseCSV(_ text: String, delimiter: Character = ",", maxRows: Int = 200, maxCols: Int = 30) -> [[String]] {
    var rows: [[String]] = []
    var row: [String] = []
    var field = ""
    var inQuotes = false
    let chars = Array(text)
    var i = 0
    while i < chars.count && rows.count < maxRows {
        let c = chars[i]
        if inQuotes {
            if c == "\"" {
                if i + 1 < chars.count && chars[i + 1] == "\"" { field.append("\""); i += 2; continue }
                inQuotes = false
            } else {
                field.append(c)
            }
        } else {
            if c == "\"" && field.isEmpty {
                inQuotes = true
            } else if c == delimiter {
                if row.count < maxCols { row.append(field) }
                field = ""
            } else if c == "\r" || c == "\n" {
                if c == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                if row.count < maxCols { row.append(field) }
                if !(row.count == 1 && row[0].isEmpty) { rows.append(row) }
                row = []; field = ""
            } else {
                field.append(c)
            }
        }
        i += 1
    }
    if (!field.isEmpty || !row.isEmpty) && rows.count < maxRows {
        if row.count < maxCols { row.append(field) }
        rows.append(row)
    }
    return rows
}

struct CSVPreviewView: View {
    let url: URL
    let delimiter: Character
    let stamp: String
    @State private var rows: [[String]] = []
    @State private var truncated = false

    var body: some View {
        let colCount = rows.map { $0.count }.max() ?? 0
        VStack(spacing: 0) {
            HStack {
                Text(delimiter == "\t" ? "TSV 表格" : "CSV 表格").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text("\(max(0, rows.count - 1)) 行 · \(colCount) 列" + (truncated ? "（已截断）" : ""))
                    .font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(Color.primary.opacity(0.03))
            Divider()
            if rows.isEmpty {
                Text("空表格").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, r in
                            HStack(spacing: 0) {
                                ForEach(0..<colCount, id: \.self) { cIdx in
                                    let val = cIdx < r.count ? r[cIdx] : ""
                                    Text(val)
                                        .font(.system(size: 11, weight: rIdx == 0 ? .semibold : .regular))
                                        .monospacedDigit()
                                        .lineLimit(1).truncationMode(.tail)
                                        .frame(width: 96, alignment: .leading)
                                        .padding(.horizontal, 6).padding(.vertical, 4)
                                }
                            }
                            .background(rIdx == 0 ? Color.primary.opacity(0.07) : (rIdx % 2 == 1 ? Color.clear : Color.primary.opacity(0.025)))
                            Divider()
                        }
                    }
                }
            }
        }
        .task(id: "\(url.path)|\(stamp)") {
            let u = url, d = delimiter
            let res = await Task.detached(priority: .userInitiated) { () -> ([[String]], Bool) in
                guard let r = readTextPreview(u, maxBytes: 128 * 1024) else { return ([], false) }
                let parsed = parseCSV(r.text, delimiter: d)
                return (parsed, r.truncated || parsed.count >= 200)
            }.value
            guard !Task.isCancelled else { return }
            rows = res.0; truncated = res.1
        }
    }
}

// MARK: - ZIP 压缩包免解压内容预览
struct ZipEntry: Identifiable {
    let id: Int
    let size: Int64
    let name: String
    var isDir: Bool { name.hasSuffix("/") }
}

func listZipEntries(_ u: URL, limit: Int = 400) -> (entries: [ZipEntry], totalFiles: Int, totalBytes: Int64) {
    let p = Process(), outPipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
    p.arguments = ["-l", "-qq", u.path]
    p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return ([], 0, 0) }
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return ([], 0, 0) }
    var entries: [ZipEntry] = [], totalFiles = 0, totalBytes: Int64 = 0
    for line in text.split(separator: "\n") {
        let trim = line.trimmingCharacters(in: .whitespaces)
        // unzip -l -qq 每行格式: "<size>  <MM-DD-YYYY> <HH:MM>   <name>"
        let parts = trim.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 4, let sz = Int64(parts[0]) else { continue }
        let name = String(parts[3])
        if name.hasPrefix("__MACOSX/") || name.hasSuffix("/.DS_Store") || name == ".DS_Store" { continue }
        totalFiles += 1; totalBytes += sz
        if entries.count < limit { entries.append(ZipEntry(id: entries.count, size: sz, name: name)) }
    }
    return (entries, totalFiles, totalBytes)
}

struct ZipPreviewView: View {
    let url: URL
    let stamp: String
    @State private var entries: [ZipEntry] = []
    @State private var totalFiles = 0
    @State private var totalBytes: Int64 = 0
    @State private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "doc.zipper").font(.system(size: 11)).foregroundStyle(.secondary)
                Text("压缩包内容").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if !loading {
                    Text("\(totalFiles) 项 · \(fmtBytes(totalBytes))").font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(Color.primary.opacity(0.03))
            Divider()
            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                Text("无法读取压缩包内容或为空").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { e in
                            HStack(spacing: 6) {
                                Image(systemName: e.isDir ? "folder" : "doc").font(.system(size: 10.5)).foregroundStyle(.secondary).frame(width: 13)
                                Text(e.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                if !e.isDir {
                                    Text(fmtBytes(e.size)).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                            .padding(.horizontal, 10).padding(.vertical, 2)
                        }
                        if totalFiles > entries.count {
                            Text("… 还有 \(totalFiles - entries.count) 个项目").font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                        }
                    }.padding(.vertical, 4)
                }
            }
        }
        .task(id: "\(url.path)|\(stamp)") {
            loading = true
            let u = url
            let res = await Task.detached(priority: .userInitiated) { listZipEntries(u) }.value
            guard !Task.isCancelled else { return }
            entries = res.entries; totalFiles = res.totalFiles; totalBytes = res.totalBytes; loading = false
        }
    }
}
