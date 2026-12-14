import SwiftUI
import AppKit
import Foundation
import SQLite3

// MARK: - v0.8 / v0.9 富预览：代码/配置高亮、Markdown 排版与编辑、CSV 表格、SQLite 只读浏览、双文件行级 Diff、ZIP/TAR 免解压查看与单文件提取

enum ArchiveFormat: Equatable {
    case zip
    case tar
}

enum RichPreviewKind: Equatable {
    case markdown
    case csv(Character)
    case archive(ArchiveFormat)
    case sqlite
    case code(String)

    /// 兼容旧自测判等
    static var zip: RichPreviewKind { .archive(.zip) }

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
    static let sqliteExts: Set<String> = ["sqlite", "sqlite3", "db", "db3"]
    static let tarExts: Set<String> = ["tar", "tgz", "tbz", "tbz2", "txz"]

    static func detect(_ u: URL) -> RichPreviewKind? {
        let name = u.lastPathComponent.lowercased()
        let ext = u.pathExtension.lowercased()
        if ext == "md" || ext == "markdown" || ext == "mdown" { return .markdown }
        if ext == "csv" { return .csv(",") }
        if ext == "tsv" { return .csv("\t") }
        if ext == "zip" { return .archive(.zip) }
        if tarExts.contains(ext) || name.hasSuffix(".tar.gz") || name.hasSuffix(".tar.bz2") || name.hasSuffix(".tar.xz") {
            return .archive(.tar)
        }
        if sqliteExts.contains(ext) {
            if !FileManager.default.fileExists(atPath: u.path) || isSQLiteHeader(u) { return .sqlite }
        }
        if let l = codeExts[ext] { return .code(l) }
        if let l = codeNames[name] { return .code(l) }
        return nil
    }
}

/// 校验 SQLite 16 字节文件魔数（避免非 SQLite 的 .db 文件误入表浏览器）
func isSQLiteHeader(_ u: URL) -> Bool {
    guard let fh = try? FileHandle(forReadingFrom: u) else { return false }
    defer { try? fh.close() }
    let head = fh.readData(ofLength: 16)
    guard head.count >= 15, let s = String(data: head.prefix(15), encoding: .ascii) else { return false }
    return s == "SQLite format 3"
}

/// 读取文本预览内容（默认上限 128 KB，避免打开几百 MB 日志/JSON 拖慢内存与主线程）
func readTextPreview(_ u: URL, maxBytes: Int = 128 * 1024) -> (text: String, truncated: Bool)? {
    guard let fh = try? FileHandle(forReadingFrom: u) else { return nil }
    defer { try? fh.close() }
    let data = fh.readData(ofLength: maxBytes + 1)
    // 前 4 KB 含 NUL 字节且非 UTF-16 BOM 时视为二进制文件，不当成文本 Diff
    let probe = data.prefix(4096)
    let hasUTF16BOM = probe.count >= 2 && ((probe[0] == 0xFF && probe[1] == 0xFE) || (probe[0] == 0xFE && probe[1] == 0xFF))
    if !hasUTF16BOM && probe.contains(0) { return nil }
    let truncated = data.count > maxBytes
    let slice = truncated ? data.prefix(maxBytes) : data
    if let s = String(data: slice, encoding: .utf8) { return (s, truncated) }
    if hasUTF16BOM, let s = String(data: slice, encoding: .utf16) { return (s, truncated) }
    if let s = String(data: slice, encoding: .isoLatin1) { return (s, truncated) }
    return nil
}

/// 判断文件是否适合做双文件文本行级 Diff
func isDiffableTextFile(_ it: FileItem) -> Bool {
    guard !it.isFolderLike, it.size <= 512 * 1024 else { return false }
    let u = it.url
    if isAVMedia(u) || isImageFile(u) { return false }
    let ext = u.pathExtension.lowercased()
    if ext == "txt" || ext == "log" || ext == "md" || ext == "markdown" || ext == "csv" || ext == "tsv" { return true }
    if RichPreviewKind.codeExts[ext] != nil || RichPreviewKind.codeNames[u.lastPathComponent.lowercased()] != nil { return true }
    if ["pdf", "zip", "tar", "gz", "tgz", "dmg", "pkg", "sqlite", "sqlite3", "db", "app"].contains(ext) { return false }
    return readTextPreview(u, maxBytes: 4096) != nil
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

// MARK: - v0.9 SQLite 只读表浏览（直接调用系统 libsqlite3，零外部依赖）
struct SQLiteColumnInfo: Identifiable, Equatable {
    let id: Int
    let name: String
    let type: String
    let notNull: Bool
    let isPK: Bool
}

struct SQLiteTablePage: Equatable {
    var tables: [String] = []
    var activeTable: String = ""
    var columns: [SQLiteColumnInfo] = []
    var rows: [[String]] = []
    var totalRows: Int = 0
    var error: String?
}

enum SQLiteInspector {
    static func quoteIdent(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func openReadOnly(_ u: URL) -> OpaquePointer? {
        var db: OpaquePointer?
        if sqlite3_open_v2(u.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db = db {
            _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
            sqlite3_busy_timeout(db, 500)
            return db
        }
        if let db = db { sqlite3_close(db) }
        return nil
    }

    static func listTables(_ u: URL) -> [String] {
        guard let db = openReadOnly(u) else { return [] }
        defer { sqlite3_close(db) }
        let sql = "SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { out.append(String(cString: c)) }
        }
        return out
    }

    static func loadTable(_ u: URL, table requested: String? = nil, limit: Int = 200, offset: Int = 0) -> SQLiteTablePage {
        var page = SQLiteTablePage()
        guard let db = openReadOnly(u) else {
            page.error = "无法以只读方式打开 SQLite 数据库"
            return page
        }
        defer { sqlite3_close(db) }

        // 1) 表与视图列表
        var tStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name;", -1, &tStmt, nil) == SQLITE_OK {
            while sqlite3_step(tStmt) == SQLITE_ROW {
                if let c = sqlite3_column_text(tStmt, 0) { page.tables.append(String(cString: c)) }
            }
            sqlite3_finalize(tStmt)
        }
        guard let chosen = (requested.flatMap { page.tables.contains($0) ? $0 : nil }) ?? page.tables.first else {
            return page
        }
        page.activeTable = chosen
        let qTable = quoteIdent(chosen)

        // 2) Schema 列信息
        var cStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(qTable));", -1, &cStmt, nil) == SQLITE_OK {
            while sqlite3_step(cStmt) == SQLITE_ROW {
                let cid = Int(sqlite3_column_int(cStmt, 0))
                let name = sqlite3_column_text(cStmt, 1).map { String(cString: $0) } ?? "col\(cid)"
                let type = sqlite3_column_text(cStmt, 2).map { String(cString: $0) } ?? ""
                let nn = sqlite3_column_int(cStmt, 3) != 0
                let pk = sqlite3_column_int(cStmt, 5) != 0
                page.columns.append(SQLiteColumnInfo(id: cid, name: name, type: type, notNull: nn, isPK: pk))
            }
            sqlite3_finalize(cStmt)
        }

        // 3) 行总数
        var cntStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(qTable);", -1, &cntStmt, nil) == SQLITE_OK {
            if sqlite3_step(cntStmt) == SQLITE_ROW { page.totalRows = Int(sqlite3_column_int64(cntStmt, 0)) }
            sqlite3_finalize(cntStmt)
        }

        // 4) 分页读取前 limit 行（最多取前 30 列防止超宽表撑爆视图）
        var dStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT * FROM \(qTable) LIMIT \(max(1, limit)) OFFSET \(max(0, offset));", -1, &dStmt, nil) == SQLITE_OK {
            let nCols = min(30, Int(sqlite3_column_count(dStmt)))
            if page.columns.isEmpty && nCols > 0 {
                for i in 0..<nCols {
                    let nm = sqlite3_column_name(dStmt, Int32(i)).map { String(cString: $0) } ?? "col\(i)"
                    page.columns.append(SQLiteColumnInfo(id: i, name: nm, type: "", notNull: false, isPK: false))
                }
            }
            while sqlite3_step(dStmt) == SQLITE_ROW {
                var r: [String] = []
                r.reserveCapacity(nCols)
                for i in 0..<nCols {
                    let colIdx = Int32(i)
                    switch sqlite3_column_type(dStmt, colIdx) {
                    case SQLITE_NULL:
                        r.append("NULL")
                    case SQLITE_BLOB:
                        let bytes = sqlite3_column_bytes(dStmt, colIdx)
                        r.append("<BLOB \(bytes)B>")
                    default:
                        if let txt = sqlite3_column_text(dStmt, colIdx) {
                            let s = String(cString: txt)
                            r.append(s.count > 240 ? String(s.prefix(240)) + "…" : s)
                        } else {
                            r.append("")
                        }
                    }
                }
                page.rows.append(r)
            }
            sqlite3_finalize(dStmt)
        }
        return page
    }
}

struct SQLitePreviewView: View {
    let url: URL
    let stamp: String
    private let pageSize = 200
    @State private var data = SQLiteTablePage()
    @State private var selectedTable = ""
    @State private var showSchema = false
    @State private var pageIndex = 0
    @State private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "cylinder.split.1x2").font(.system(size: 11)).foregroundStyle(accentA)
                if data.tables.isEmpty {
                    Text("SQLite").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                } else {
                    Picker("", selection: $selectedTable) {
                        ForEach(data.tables, id: \.self) { t in Text(t).tag(t) }
                    }
                    .labelsHidden().controlSize(.mini).frame(maxWidth: 130)
                    .onChange(of: selectedTable) { newTable in
                        if newTable != data.activeTable { pageIndex = 0; reload(table: newTable, page: 0) }
                    }
                }
                Spacer(minLength: 4)
                if !data.tables.isEmpty {
                    Text("\(data.totalRows) 行").font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                    if !showSchema && data.totalRows > pageSize {
                        Button { if pageIndex > 0 { pageIndex -= 1; reload(table: selectedTable, page: pageIndex) } } label: {
                            Image(systemName: "chevron.left").font(.system(size: 9, weight: .bold))
                        }.buttonStyle(.borderless).disabled(pageIndex == 0)
                        Text("\(pageIndex + 1)/\(max(1, (data.totalRows + pageSize - 1) / pageSize))")
                            .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                        Button {
                            if (pageIndex + 1) * pageSize < data.totalRows { pageIndex += 1; reload(table: selectedTable, page: pageIndex) }
                        } label: {
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                        }.buttonStyle(.borderless).disabled((pageIndex + 1) * pageSize >= data.totalRows)
                    }
                    Button(showSchema ? "数据" : "结构") { showSchema.toggle() }
                        .buttonStyle(.borderless).font(.system(size: 10.5, weight: .medium))
                }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(Color.primary.opacity(0.03))
            Divider()

            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = data.error {
                Text(err).font(.caption).foregroundStyle(.orange).padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if data.tables.isEmpty {
                Text("数据库中没有数据表").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showSchema {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(data.columns) { col in
                            HStack(spacing: 6) {
                                Text(col.name).font(.system(size: 11.5, weight: .medium))
                                if col.isPK {
                                    Text("PK").font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(RoundedRectangle(cornerRadius: 3).fill(accentA.opacity(0.16)))
                                        .foregroundStyle(accentA)
                                }
                                if col.notNull {
                                    Text("NOT NULL").font(.system(size: 9)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(col.type.isEmpty ? "ANY" : col.type).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            Divider()
                        }
                    }
                }
            } else {
                let cols = Array(data.columns.prefix(30))
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 0) {
                            ForEach(cols) { col in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(col.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                    if !col.type.isEmpty {
                                        Text(col.type).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                                .frame(width: 104, alignment: .leading)
                                .padding(.horizontal, 6).padding(.vertical, 4)
                            }
                        }
                        .background(Color.primary.opacity(0.07))
                        Divider()
                        ForEach(Array(data.rows.enumerated()), id: \.offset) { rIdx, r in
                            HStack(spacing: 0) {
                                ForEach(0..<cols.count, id: \.self) { cIdx in
                                    let val = cIdx < r.count ? r[cIdx] : ""
                                    Text(val)
                                        .font(.system(size: 11))
                                        .foregroundStyle(val == "NULL" ? .tertiary : .primary)
                                        .monospacedDigit()
                                        .lineLimit(1).truncationMode(.tail)
                                        .frame(width: 104, alignment: .leading)
                                        .padding(.horizontal, 6).padding(.vertical, 3.5)
                                }
                            }
                            .background(rIdx % 2 == 1 ? Color.primary.opacity(0.025) : Color.clear)
                            Divider()
                        }
                    }
                }
            }
        }
        .task(id: "\(url.path)|\(stamp)") {
            pageIndex = 0
            reload(table: nil, page: 0)
        }
    }

    private func reload(table: String?, page: Int) {
        loading = true
        let u = url, lim = pageSize, off = page * pageSize
        Task.detached(priority: .userInitiated) {
            let res = SQLiteInspector.loadTable(u, table: table, limit: lim, offset: off)
            await MainActor.run {
                data = res
                if selectedTable != res.activeTable { selectedTable = res.activeTable }
                loading = false
            }
        }
    }
}

// MARK: - v0.9 双文本文件原生行级 Diff（Swift 标准库 CollectionDifference）
enum DiffLineKind: Equatable {
    case unchanged(oldLine: Int, newLine: Int, text: String)
    case removed(oldLine: Int, text: String)
    case added(newLine: Int, text: String)
    case collapsed(count: Int)
}

struct TextDiffResult: Equatable {
    let lines: [DiffLineKind]
    let addedCount: Int
    let removedCount: Int
    let truncated: Bool
}

func computeUnifiedDiff(oldText: String, newText: String, maxLines: Int = 2500, contextLines: Int? = 3) -> TextDiffResult {
    let rawOld = oldText.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    let rawNew = newText.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
    let truncated = rawOld.count > maxLines || rawNew.count > maxLines
    let oldLines = Array(rawOld.prefix(maxLines))
    let newLines = Array(rawNew.prefix(maxLines))

    let diff = newLines.difference(from: oldLines)
    var removedSet = Set<Int>()
    var insertedMap: [Int: String] = [:]
    for change in diff {
        switch change {
        case .remove(let offset, _, _): removedSet.insert(offset)
        case .insert(let offset, let element, _): insertedMap[offset] = element
        }
    }

    var full: [DiffLineKind] = []
    full.reserveCapacity(oldLines.count + insertedMap.count)
    var i = 0, j = 0
    while i < oldLines.count || j < newLines.count {
        if i < oldLines.count && removedSet.contains(i) {
            full.append(.removed(oldLine: i + 1, text: oldLines[i]))
            i += 1
        } else if let ins = insertedMap[j] {
            full.append(.added(newLine: j + 1, text: ins))
            j += 1
        } else if i < oldLines.count && j < newLines.count {
            full.append(.unchanged(oldLine: i + 1, newLine: j + 1, text: oldLines[i]))
            i += 1; j += 1
        } else if i < oldLines.count {
            full.append(.removed(oldLine: i + 1, text: oldLines[i]))
            i += 1
        } else if j < newLines.count {
            full.append(.added(newLine: j + 1, text: newLines[j]))
            j += 1
        }
    }

    let added = insertedMap.count
    let removed = removedSet.count
    guard let ctx = contextLines, ctx >= 0 else {
        return TextDiffResult(lines: full, addedCount: added, removedCount: removed, truncated: truncated)
    }

    // 折叠连续不变的上下文行
    var keep = Array(repeating: false, count: full.count)
    for idx in full.indices {
        switch full[idx] {
        case .added, .removed:
            for k in max(0, idx - ctx)...min(full.count - 1, idx + ctx) { keep[k] = true }
        default: break
        }
    }
    var compact: [DiffLineKind] = []
    var idx = 0
    while idx < full.count {
        if keep[idx] {
            compact.append(full[idx]); idx += 1
        } else {
            var end = idx
            while end < full.count && !keep[end] { end += 1 }
            compact.append(.collapsed(count: end - idx))
            idx = end
        }
    }
    return TextDiffResult(lines: compact, addedCount: added, removedCount: removed, truncated: truncated)
}

struct TwoFileDiffPreview: View {
    let first: FileItem
    let second: FileItem
    @State private var swapped = false
    @State private var onlyContext = true
    @State private var result = TextDiffResult(lines: [], addedCount: 0, removedCount: 0, truncated: false)
    @State private var loading = true

    var baseItem: FileItem { swapped ? second : first }
    var targetItem: FileItem { swapped ? first : second }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.left.arrow.right.doc.on.clipboard").font(.system(size: 11)).foregroundStyle(accentA)
                    Text("双文件行级对比").font(.system(size: 11.5, weight: .semibold))
                    Spacer()
                    Text("+\(result.addedCount)").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(.green)
                    Text("-\(result.removedCount)").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(.red)
                    Button { swapped.toggle() } label: { Image(systemName: "arrow.up.arrow.down").font(.system(size: 10)) }
                        .buttonStyle(.borderless).help("互换基准与对比文件")
                    Button(onlyContext ? "全文" : "折叠") { onlyContext.toggle() }
                        .buttonStyle(.borderless).font(.system(size: 10.5))
                }
                HStack(spacing: 4) {
                    Text("基准：\(baseItem.name)").lineLimit(1).truncationMode(.middle)
                    Text("→").foregroundStyle(.tertiary)
                    Text("新：\(targetItem.name)").lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.primary.opacity(0.03))
            Divider()

            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if result.addedCount == 0 && result.removedCount == 0 {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 28)).foregroundStyle(.green)
                    Text("两份文本内容完全相同").font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(result.lines.enumerated()), id: \.offset) { _, line in
                            diffRow(line)
                        }
                        if result.truncated {
                            Text("… 文件较长，仅对比前 2500 行").font(.caption2).foregroundStyle(.orange).padding(8)
                        }
                    }
                    .textSelection(.enabled)
                }
            }
        }
        .task(id: "\(baseItem.url.path)|\(targetItem.url.path)|\(onlyContext)|\(baseItem.modified?.timeIntervalSince1970 ?? 0)|\(targetItem.modified?.timeIntervalSince1970 ?? 0)") {
            loading = true
            let u1 = baseItem.url, u2 = targetItem.url, ctx: Int? = onlyContext ? 3 : nil
            let diffRes = await Task.detached(priority: .userInitiated) { () -> TextDiffResult in
                let t1 = readTextPreview(u1, maxBytes: 256 * 1024)
                let t2 = readTextPreview(u2, maxBytes: 256 * 1024)
                let r = computeUnifiedDiff(oldText: t1?.text ?? "", newText: t2?.text ?? "", contextLines: ctx)
                return TextDiffResult(lines: r.lines, addedCount: r.addedCount, removedCount: r.removedCount,
                                      truncated: r.truncated || (t1?.truncated == true) || (t2?.truncated == true))
            }.value
            guard !Task.isCancelled else { return }
            result = diffRes; loading = false
        }
    }

    @ViewBuilder func diffRow(_ line: DiffLineKind) -> some View {
        switch line {
        case .collapsed(let cnt):
            Text("⋯ 省略 \(cnt) 行相同内容 ⋯")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.04))
        case .unchanged(let o, _, let s):
            HStack(spacing: 6) {
                Text("\(o)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary).frame(width: 30, alignment: .trailing)
                Text(" " + s).font(.system(size: 11, design: .monospaced)).foregroundStyle(.primary)
            }
            .padding(.horizontal, 6).padding(.vertical, 1)
        case .removed(let o, let s):
            HStack(spacing: 6) {
                Text("\(o)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.red.opacity(0.75)).frame(width: 30, alignment: .trailing)
                Text("-" + s).font(.system(size: 11, design: .monospaced)).foregroundStyle(.red)
            }
            .padding(.horizontal, 6).padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.10))
        case .added(let n, let s):
            HStack(spacing: 6) {
                Text("\(n)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.green.opacity(0.8)).frame(width: 30, alignment: .trailing)
                Text("+" + s).font(.system(size: 11, design: .monospaced)).foregroundStyle(.green)
            }
            .padding(.horizontal, 6).padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.11))
        }
    }
}

// MARK: - ZIP / TAR 压缩包免解压内容浏览与单文件安全提取
struct ZipEntry: Identifiable, Equatable {
    let id: Int
    let size: Int64
    let name: String
    var isDir: Bool { name.hasSuffix("/") }
}

func listZipEntries(_ u: URL, limit: Int = 400) -> (entries: [ZipEntry], totalFiles: Int, totalBytes: Int64) {
    listArchiveEntries(u, format: .zip, limit: limit)
}

func listArchiveEntries(_ u: URL, format: ArchiveFormat, limit: Int = 400) -> (entries: [ZipEntry], totalFiles: Int, totalBytes: Int64) {
    let p = Process(), outPipe = Pipe()
    switch format {
    case .zip:
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-l", "-qq", u.path]
    case .tar:
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-tvf", u.path]
    }
    p.standardOutput = outPipe; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return ([], 0, 0) }
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return ([], 0, 0) }

    var entries: [ZipEntry] = [], totalFiles = 0, totalBytes: Int64 = 0
    for line in text.split(separator: "\n") {
        let trim = line.trimmingCharacters(in: .whitespaces)
        switch format {
        case .zip:
            // unzip -l -qq 每行格式: "<size>  <MM-DD-YYYY> <HH:MM>   <name>"
            let parts = trim.split(maxSplits: 3, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 4, let sz = Int64(parts[0]) else { continue }
            let name = String(parts[3])
            if name.hasPrefix("__MACOSX/") || name.hasSuffix("/.DS_Store") || name == ".DS_Store" { continue }
            totalFiles += 1; totalBytes += sz
            if entries.count < limit { entries.append(ZipEntry(id: entries.count, size: sz, name: name)) }
        case .tar:
            // bsdtar -tvf 每行格式: "drwxr-xr-x  0 user group       0 Dec 13 14:00 folder/file"
            let parts = trim.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 9 else { continue }
            let sz = Int64(parts[4]) ?? 0
            var name = String(parts[8])
            if let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            if name.hasPrefix("./") { name = String(name.dropFirst(2)) }
            if name.isEmpty || name == "." || name.hasPrefix("__MACOSX/") || name.hasSuffix("/.DS_Store") || name == ".DS_Store" { continue }
            totalFiles += 1; totalBytes += sz
            if entries.count < limit { entries.append(ZipEntry(id: entries.count, size: sz, name: name)) }
        }
    }
    return (entries, totalFiles, totalBytes)
}

/// 转义 unzip 文件名参数中的通配符，防止含 [ ] * ? 的文件名提取失败
private func escapeUnzipPattern(_ s: String) -> String {
    var out = ""
    for ch in s {
        if ch == "[" || ch == "]" || ch == "*" || ch == "?" || ch == "\\" { out.append("\\") }
        out.append(ch)
    }
    return out
}

/// 安全提取归档包内的指定文件到目标文件夹（拦截 .. 路径穿越，自动处理重名并返回新生成的文件列表以供 ⌥⌘Z 撤销）
func extractArchiveEntries(archive: URL, format: ArchiveFormat, entryNames: [String], to destDir: URL) throws -> [URL] {
    let cleanNames = entryNames.filter { !$0.isEmpty }
    guard !cleanNames.isEmpty else { throw FBError("请先勾选要提取的项目。") }
    for n in cleanNames {
        let comps = n.split(separator: "/")
        if n.hasPrefix("/") || comps.contains("..") {
            throw FBError("归档路径不安全，已拦截提取：\(n)")
        }
    }
    let fm = FileManager.default
    let targetDir = destDir.standardizedFileURL
    let stage = targetDir.appendingPathComponent(".fb-extract-\(UUID().uuidString)")
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: stage) }

    let p = Process(), errPipe = Pipe()
    switch format {
    case .zip:
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        let args = cleanNames.map { $0.hasSuffix("/") ? escapeUnzipPattern($0) + "*" : escapeUnzipPattern($0) }
        p.arguments = ["-qq", "-o", archive.path] + args + ["-d", stage.path]
    case .tar:
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-xf", archive.path, "-C", stage.path, "--"] + cleanNames
    }
    p.standardOutput = FileHandle.nullDevice; p.standardError = errPipe
    try p.run()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else {
        let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        throw FBError("提取失败：\(msg.isEmpty ? "退出码 \(p.terminationStatus)" : msg)")
    }

    var created: [URL] = []
    for n in cleanNames {
        let trimmed = n.hasSuffix("/") ? String(n.dropLast()) : n
        let extracted = stage.appendingPathComponent(trimmed)
        guard fm.fileExists(atPath: extracted.path) else { continue }
        let baseName = extracted.lastPathComponent
        let dst = uniqueURL(in: targetDir, name: baseName, copy: false)
        try fm.moveItem(at: extracted, to: dst)
        created.append(dst)
    }
    return created
}

struct ZipPreviewView: View {
    @EnvironmentObject var app: AppState
    let url: URL
    var format: ArchiveFormat = .zip
    let stamp: String
    @State private var entries: [ZipEntry] = []
    @State private var totalFiles = 0
    @State private var totalBytes: Int64 = 0
    @State private var loading = true
    @State private var filterText = ""
    @State private var checked: Set<String> = []
    @State private var extracting = false
    @State private var extractHint: String?

    var visibleEntries: [ZipEntry] {
        let q = filterText.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return entries }
        return entries.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.zipper").font(.system(size: 11)).foregroundStyle(accentA)
                Text(format == .zip ? "ZIP 归档" : "TAR 归档").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                if !loading {
                    Text("\(totalFiles) 项 · \(fmtBytes(totalBytes))").font(.system(size: 10.5)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(.horizontal, 10).frame(height: 26)
            .background(Color.primary.opacity(0.03))
            Divider()

            if !loading && !entries.isEmpty {
                HStack(spacing: 6) {
                    TextField("过滤包内路径…", text: $filterText)
                        .textFieldStyle(.roundedBorder).controlSize(.mini)
                    if !checked.isEmpty {
                        Button("清空(\(checked.count))") { checked.removeAll() }.buttonStyle(.borderless).font(.system(size: 10))
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }

            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                Text("无法读取压缩包内容或为空").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(visibleEntries) { e in
                            let isChecked = checked.contains(e.name)
                            HStack(spacing: 6) {
                                Button {
                                    if isChecked { checked.remove(e.name) } else { checked.insert(e.name) }
                                } label: {
                                    Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 11))
                                        .foregroundStyle(isChecked ? accentA : .secondary)
                                }
                                .buttonStyle(.plain)

                                Image(systemName: e.isDir ? "folder" : "doc").font(.system(size: 10.5)).foregroundStyle(.secondary).frame(width: 13)
                                Text(e.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                                if !e.isDir {
                                    Text(fmtBytes(e.size)).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                                }
                                Button {
                                    extractNames([e.name], toOtherPane: false)
                                } label: {
                                    Image(systemName: "arrow.down.doc").font(.system(size: 10.5))
                                }
                                .buttonStyle(.borderless)
                                .disabled(extracting)
                                .help("仅提取此项到当前文件夹（无需全包解压）")
                            }
                            .padding(.horizontal, 8).padding(.vertical, 2)
                        }
                        if totalFiles > entries.count && filterText.isEmpty {
                            Text("… 还有 \(totalFiles - entries.count) 个项目").font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
                        }
                    }.padding(.vertical, 4)
                }

                Divider()
                HStack(spacing: 6) {
                    if let hint = extractHint {
                        Text(hint).font(.system(size: 10)).foregroundStyle(.green).lineLimit(1)
                    } else {
                        Text(checked.isEmpty ? "点按右侧图标或勾选提取单文件" : "已选 \(checked.count) 项")
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 2)
                    Button("提取到当前栏") {
                        extractNames(Array(checked), toOtherPane: false)
                    }
                    .controlSize(.mini)
                    .disabled(checked.isEmpty || extracting)
                    if app.dual {
                        Button("提取到另一栏") {
                            extractNames(Array(checked), toOtherPane: true)
                        }
                        .controlSize(.mini)
                        .disabled(checked.isEmpty || extracting)
                    }
                }
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color.primary.opacity(0.03))
            }
        }
        .task(id: "\(url.path)|\(stamp)") {
            loading = true; checked.removeAll(); extractHint = nil
            let u = url, fmt = format
            let res = await Task.detached(priority: .userInitiated) { listArchiveEntries(u, format: fmt) }.value
            guard !Task.isCancelled else { return }
            entries = res.entries; totalFiles = res.totalFiles; totalBytes = res.totalBytes; loading = false
        }
    }

    private func extractNames(_ names: [String], toOtherPane: Bool) {
        guard !names.isEmpty, !extracting else { return }
        let targetTab = toOtherPane && app.dual ? app.otherTab : app.activeTab
        guard !targetTab.isGlobalSearch else {
            app.showError("无法提取到这里", "请先结束搜索，或切换到普通文件夹。")
            return
        }
        let dest = (targetTab.viewMode == .column ? targetTab.columnChain.last : nil) ?? targetTab.path
        extracting = true; extractHint = nil
        let arch = url, fmt = format
        DispatchQueue.global(qos: .userInitiated).async {
            let res = Result { try extractArchiveEntries(archive: arch, format: fmt, entryNames: names, to: dest) }
            DispatchQueue.main.async {
                extracting = false
                switch res {
                case .success(let created):
                    if !created.isEmpty {
                        app.recordUndo(.created(created))
                        targetTab.selection = Set(created.map { $0.standardizedFileURL })
                        app.reload(dirs: [dest])
                        extractHint = "已提取 \(created.count) 项"
                        checked.removeAll()
                    }
                case .failure(let e):
                    app.showError("提取失败", e.localizedDescription)
                }
            }
        }
    }
}
