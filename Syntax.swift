import AppKit
import Foundation

// MARK: - v0.8 预览：代码 / 配置的轻量语法着色，Markdown 的排版
// 只用系统 API（Foundation 扫描 + NSAttributedString / AttributedString）。没有第三方高亮库。
// 着色是单次线性扫描，给预览看，不是一个语言服务器。

enum CodeLanguage: String, Sendable, CaseIterable {
    case swift, c, python, javascript, go, rust, java, ruby, php, shell, css, sql, json, jsonc, yaml, toml, xml, ini, docker

    var title: String {
        switch self {
        case .swift: return "Swift"
        case .c: return "C"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        case .go: return "Go"
        case .rust: return "Rust"
        case .java: return "Java"
        case .ruby: return "Ruby"
        case .php: return "PHP"
        case .shell: return "Shell"
        case .css: return "CSS"
        case .sql: return "SQL"
        case .json, .jsonc: return "JSON"
        case .yaml: return "YAML"
        case .toml: return "TOML"
        case .xml: return "XML"
        case .ini: return FBString.t("配置", "Config")
        case .docker: return "Dockerfile"
        }
    }
}

enum SyntaxKind: Int, Sendable { case plain, keyword, typeName, string, comment, number }

struct SyntaxRun: Sendable {
    var start: Int
    var end: Int
    var kind: SyntaxKind
}

struct SyntaxDocument: Sendable {
    var text: String
    var runs: [SyntaxRun]
    var note: String
    var binary = false
    static let empty = SyntaxDocument(text: "", runs: [], note: "")
}

enum TextPreview {
    /// 代码预览最多读这么多；再大只着色前面这一段，避免把大文件整份拉进内存。
    static let syntaxCap = 256 * 1024
    /// Markdown 排版上限。编辑可以打开到 editCap，超过则只能看、不能在预览里改。
    static let markdownRenderCap = 128 * 1024
    static let markdownEditCap = 1024 * 1024

    struct Loaded: Sendable {
        var text: String
        var bytes: Data
        var truncated: Bool
        var binary: Bool
        var canEdit: Bool
        var note: String
    }

    static func load(_ url: URL, maxBytes: Int, allowEdit: Bool) -> Loaded {
        let empty = Loaded(text: "", bytes: Data(), truncated: false, binary: false, canEdit: false, note: FBString.t("无法读取这个文件。", "Couldn’t read this file."))
        guard let handle = try? FileHandle(forReadingFrom: url) else { return empty }
        defer { try? handle.close() }
        let raw = (try? handle.read(upToCount: maxBytes + 1)) ?? Data()
        let truncated = raw.count > maxBytes
        var slice = truncated ? raw.prefix(maxBytes) : raw[...]
        if slice.prefix(4096).contains(where: { $0 == 0 }) {
            return Loaded(text: "", bytes: Data(), truncated: truncated, binary: true, canEdit: false,
                          note: FBString.t("这不是文本文件，仍用快速查看。", "This isn’t a text file. Quick Look is used instead."))
        }
        if slice.starts(with: [UInt8(0xEF), 0xBB, 0xBF]) { slice = slice.dropFirst(3) }
        var bytes = Data(slice)
        while !bytes.isEmpty && String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        guard let text = String(data: bytes, encoding: .utf8) else {
            return Loaded(text: "", bytes: Data(), truncated: truncated, binary: true, canEdit: false,
                          note: FBString.t("无法按文本打开这个文件。", "Couldn’t open this file as text."))
        }
        let canEdit = allowEdit && !truncated
        var note = ""
        if truncated {
            note = allowEdit
                ? FBString.t("文件太大，预览里不能编辑。", "This file is too large to edit here.")
                : FBString.t("只显示前 \(maxBytes / 1024) KB。", "Showing the first \(maxBytes / 1024) KB.")
        }
        return Loaded(text: text, bytes: bytes, truncated: truncated, binary: false, canEdit: canEdit, note: note)
    }
}

enum SyntaxHighlight {
    static func language(for url: URL) -> CodeLanguage? {
        let name = url.lastPathComponent.lowercased()
        switch name {
        case "dockerfile": return .docker
        case "makefile", "gnumakefile": return .shell
        case "podfile", "gemfile", "rakefile", "fastfile": return .ruby
        default: break
        }
        switch url.pathExtension.lowercased() {
        case "swift": return .swift
        case "c", "h", "m", "mm", "cc", "cpp", "cxx", "hpp", "hh", "cs": return .c
        case "py", "pyi": return .python
        case "js", "jsx", "mjs", "cjs", "ts", "tsx": return .javascript
        case "go": return .go
        case "rs": return .rust
        case "java", "kt", "kts", "scala": return .java
        case "rb": return .ruby
        case "php": return .php
        case "sh", "bash", "zsh", "fish": return .shell
        case "css", "scss", "less": return .css
        case "sql": return .sql
        case "json": return .json
        case "jsonc": return .jsonc
        case "yml", "yaml": return .yaml
        case "toml": return .toml
        case "xml", "plist", "html", "htm", "xhtml", "svg": return .xml
        case "ini", "conf", "cfg", "properties", "env", "gitignore", "editorconfig": return .ini
        default: return nil
        }
    }

    static func load(_ url: URL, language: CodeLanguage) -> SyntaxDocument {
        let loaded = TextPreview.load(url, maxBytes: TextPreview.syntaxCap, allowEdit: false)
        if loaded.binary { return SyntaxDocument(text: "", runs: [], note: loaded.note, binary: true) }
        return SyntaxDocument(text: loaded.text, runs: parse(loaded.text, language: language), note: loaded.note)
    }

    static func parse(_ text: String, language: CodeLanguage) -> [SyntaxRun] {
        let ns = text as NSString
        let len = ns.length
        let style = styles(language)
        var runs: [SyntaxRun] = []
        runs.reserveCapacity(min(4096, len / 8 + 1))
        func paint(_ a: Int, _ b: Int, _ k: SyntaxKind) {
            if b > a && k != .plain { runs.append(SyntaxRun(start: a, end: b, kind: k)) }
        }
        var i = 0
        while i < len {
            let c = ns.character(at: i)
            if c == 32 || c == 9 || c == 10 || c == 13 { i += 1; continue }
            if let end = lineCommentEnd(ns, i, len, style) { paint(i, end, .comment); i = end; continue }
            if let end = blockCommentEnd(ns, i, len, style) { paint(i, end, .comment); i = end; continue }
            if language == .swift, let end = rawStringEnd(ns, i, len) { paint(i, end, .string); i = end; continue }
            if let end = stringEnd(ns, i, len, style) { paint(i, end, .string); i = end; continue }
            if isDigit(c), let end = numberEnd(ns, i, len) { paint(i, end, .number); i = end; continue }
            if isIdentStart(c) {
                let start = i
                i += 1
                while i < len && isIdent(ns.character(at: i)) { i += 1 }
                let word = ns.substring(with: NSRange(location: start, length: i - start))
                let key = style.ignoreCase ? word.lowercased() : word
                if style.keywords.contains(key) { paint(start, i, .keyword) }
                else if style.types && word.first?.isUppercase == true { paint(start, i, .typeName) }
                continue
            }
            i += 1
        }
        return runs
    }

    static func render(_ doc: SyntaxDocument) -> NSAttributedString {
        let out = NSMutableAttributedString(string: doc.text)
        let full = NSRange(location: 0, length: (doc.text as NSString).length)
        guard full.length > 0 else { return out }
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        out.beginEditing()
        out.addAttribute(.font, value: font, range: full)
        out.addAttribute(.foregroundColor, value: NSColor.labelColor, range: full)
        for run in doc.runs {
            let r = NSRange(location: run.start, length: run.end - run.start)
            guard r.length > 0, r.location >= 0, NSMaxRange(r) <= full.length else { continue }
            out.addAttribute(.foregroundColor, value: color(run.kind), range: r)
        }
        out.endEditing()
        return out
    }

    static func color(_ k: SyntaxKind) -> NSColor {
        switch k {
        case .plain: return .labelColor
        case .keyword: return .systemPurple
        case .typeName: return .systemTeal
        case .string: return .systemRed
        case .comment: return .systemGreen
        case .number: return .systemOrange
        }
    }
}

// MARK: 扫描

private struct LangStyle {
    var line: [String]
    var blockStart: String?
    var blockEnd: String?
    var quotes: [unichar]
    var triple: Bool
    var keywords: Set<String>
    var ignoreCase: Bool
    var types: Bool
}

private func words(_ s: String) -> Set<String> { Set(s.split(separator: " ").map(String.init)) }

private func styles(_ lang: CodeLanguage) -> LangStyle {
    switch lang {
    case .swift:
        return LangStyle(line: ["//"], blockStart: "/*", blockEnd: "*/", quotes: [34], triple: true,
                         keywords: words("associatedtype class deinit enum extension func import init inout internal let operator private protocol public static struct subscript typealias var break case continue default defer do else fallthrough for guard if in repeat return switch where while as catch false is nil rethrows super self throw throws true try async await some any"),
                         ignoreCase: false, types: true)
    case .c:
        return LangStyle(line: ["//"], blockStart: "/*", blockEnd: "*/", quotes: [34, 39], triple: false,
                         keywords: words("auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while class namespace template typename public private protected virtual override new delete this true false nullptr include define ifdef ifndef endif pragma"),
                         ignoreCase: false, types: true)
    case .python:
        return LangStyle(line: ["#"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: true,
                         keywords: words("def class import from return if elif else for while try except finally with as pass break continue lambda yield True False None and or not in is global nonlocal async await raise"),
                         ignoreCase: false, types: true)
    case .javascript, .jsonc:
        return LangStyle(line: ["//"], blockStart: "/*", blockEnd: "*/", quotes: [34, 39, 96], triple: false,
                         keywords: words("function const let var return if else for while class import export from async await new this true false null undefined switch case break continue try catch throw typeof instanceof of in default interface type implements public private protected readonly enum namespace declare abstract as keyof extends"),
                         ignoreCase: false, types: true)
    case .go:
        return LangStyle(line: ["//"], blockStart: "/*", blockEnd: "*/", quotes: [34, 39, 96], triple: false,
                         keywords: words("break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var true false nil"),
                         ignoreCase: false, types: true)
    case .rust:
        return LangStyle(line: ["//"], blockStart: "/*", blockEnd: "*/", quotes: [34], triple: false,
                         keywords: words("as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while"),
                         ignoreCase: false, types: true)
    case .java:
        return LangStyle(line: ["//"], blockStart: "/*", blockEnd: "*/", quotes: [34, 39], triple: false,
                         keywords: words("abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null var val fun object when"),
                         ignoreCase: false, types: true)
    case .ruby:
        return LangStyle(line: ["#"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: false,
                         keywords: words("def class module end if elsif else unless case when while until for do begin rescue ensure return yield self nil true false and or not in require include attr_reader attr_accessor"),
                         ignoreCase: false, types: true)
    case .php:
        return LangStyle(line: ["//", "#"], blockStart: "/*", blockEnd: "*/", quotes: [34, 39], triple: false,
                         keywords: words("function class interface trait extends implements public private protected static final echo return if else elseif endif for foreach while do switch case break continue default try catch finally throw new clone namespace use const true false null and or xor as"),
                         ignoreCase: false, types: true)
    case .shell:
        return LangStyle(line: ["#"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: false,
                         keywords: words("if then else elif fi for do done case esac while until function return local export in"),
                         ignoreCase: false, types: false)
    case .css:
        return LangStyle(line: [], blockStart: "/*", blockEnd: "*/", quotes: [34, 39], triple: false,
                         keywords: words("color background margin padding display flex grid none auto important media import font border width height position"),
                         ignoreCase: true, types: false)
    case .sql:
        return LangStyle(line: ["--"], blockStart: "/*", blockEnd: "*/", quotes: [39], triple: false,
                         keywords: words("select from where insert update delete create table join on and or not null as by group order limit values into set inner left right outer case when then else end int text primary key foreign index drop alter union all distinct having like in is between exists true false"),
                         ignoreCase: true, types: false)
    case .json:
        return LangStyle(line: [], blockStart: nil, blockEnd: nil, quotes: [34], triple: false,
                         keywords: words("true false null"), ignoreCase: false, types: false)
    case .yaml:
        return LangStyle(line: ["#"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: false,
                         keywords: words("true false null yes no"), ignoreCase: true, types: false)
    case .toml:
        return LangStyle(line: ["#"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: false,
                         keywords: words("true false"), ignoreCase: false, types: false)
    case .xml:
        return LangStyle(line: [], blockStart: "<!--", blockEnd: "-->", quotes: [34, 39], triple: false,
                         keywords: [], ignoreCase: false, types: false)
    case .ini:
        return LangStyle(line: ["#", ";"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: false,
                         keywords: [], ignoreCase: false, types: false)
    case .docker:
        return LangStyle(line: ["#"], blockStart: nil, blockEnd: nil, quotes: [34, 39], triple: false,
                         keywords: words("from run cmd copy add entrypoint env arg workdir expose volume user label healthcheck shell stopsignal onbuild"),
                         ignoreCase: true, types: false)
    }
}

private func isDigit(_ c: unichar) -> Bool { c >= 48 && c <= 57 }
private func isIdentStart(_ c: unichar) -> Bool {
    if c == 95 { return true }
    if c < 128 { return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }
    guard let s = UnicodeScalar(UInt32(c)) else { return false }
    return CharacterSet.letters.contains(s)
}
private func isIdent(_ c: unichar) -> Bool { isIdentStart(c) || isDigit(c) }

private func starts(_ ns: NSString, _ i: Int, _ len: Int, _ marker: String) -> Bool {
    let n = (marker as NSString).length
    if i + n > len { return false }
    return ns.substring(with: NSRange(location: i, length: n)) == marker
}

private func lineCommentEnd(_ ns: NSString, _ i: Int, _ len: Int, _ style: LangStyle) -> Int? {
    guard style.line.contains(where: { starts(ns, i, len, $0) }) else { return nil }
    var j = i
    while j < len {
        let c = ns.character(at: j)
        if c == 10 || c == 13 { break }
        j += 1
    }
    return j
}

private func blockCommentEnd(_ ns: NSString, _ i: Int, _ len: Int, _ style: LangStyle) -> Int? {
    guard let a = style.blockStart, let b = style.blockEnd, starts(ns, i, len, a) else { return nil }
    let bn = (b as NSString).length
    var j = i + (a as NSString).length
    while j + bn <= len {
        if starts(ns, j, len, b) { return j + bn }
        j += 1
    }
    return len
}

private func rawStringEnd(_ ns: NSString, _ i: Int, _ len: Int) -> Int? {
    guard ns.character(at: i) == 35 else { return nil }
    var n = 0, k = i
    while k < len && ns.character(at: k) == 35 && n < 8 { n += 1; k += 1 }
    guard n > 0, k < len, ns.character(at: k) == 34 else { return nil }
    var j = k + 1
    while j < len {
        if ns.character(at: j) == 34 && j + n < len {
            var ok = true
            for h in 1...n where ns.character(at: j + h) != 35 { ok = false; break }
            if ok { return j + 1 + n }
        }
        j += 1
    }
    return len
}

private func stringEnd(_ ns: NSString, _ i: Int, _ len: Int, _ style: LangStyle) -> Int? {
    let q = ns.character(at: i)
    guard style.quotes.contains(q) else { return nil }
    let triple = style.triple && i + 2 < len && ns.character(at: i + 1) == q && ns.character(at: i + 2) == q
    var j = i + (triple ? 3 : 1)
    while j < len {
        let c = ns.character(at: j)
        if !triple && c == 92 { j += 2; continue }
        if triple {
            if c == q && j + 2 < len && ns.character(at: j + 1) == q && ns.character(at: j + 2) == q { return j + 3 }
        } else if c == q { return j + 1 }
        if !triple && (c == 10 || c == 13) { return j }
        j += 1
    }
    return len
}

private func numberEnd(_ ns: NSString, _ i: Int, _ len: Int) -> Int? {
    var j = i
    if ns.character(at: j) == 48 && j + 1 < len && (ns.character(at: j + 1) == 120 || ns.character(at: j + 1) == 88) {
        j += 2
        let start = j
        while j < len {
            let c = ns.character(at: j)
            let hex = isDigit(c) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102)
            if !hex { break }
            j += 1
        }
        return j > start ? j : nil
    }
    while j < len && isDigit(ns.character(at: j)) { j += 1 }
    if j + 1 < len && ns.character(at: j) == 46 && isDigit(ns.character(at: j + 1)) {
        j += 1
        while j < len && isDigit(ns.character(at: j)) { j += 1 }
    }
    if j < len && (ns.character(at: j) == 101 || ns.character(at: j) == 69) {
        var k = j + 1
        if k < len && (ns.character(at: k) == 43 || ns.character(at: k) == 45) { k += 1 }
        let start = k
        while k < len && isDigit(ns.character(at: k)) { k += 1 }
        if k > start { j = k }
    }
    return j > i ? j : nil
}

// MARK: Markdown 排版（系统 AttributedString）

enum MarkdownDoc {
    static func isMarkdown(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "md", "markdown", "mdown", "mkd": return true
        default: return false
        }
    }

    static func render(_ source: String) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return NSAttributedString(string: source, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        }
        let out = NSMutableAttributedString()
        let body = NSMutableParagraphStyle()
        body.lineSpacing = 3
        body.paragraphSpacing = 8
        let heading = NSMutableParagraphStyle()
        heading.lineSpacing = 2
        heading.paragraphSpacingBefore = 10
        heading.paragraphSpacing = 6
        let code = NSMutableParagraphStyle()
        code.lineSpacing = 1
        code.paragraphSpacing = 8
        code.headIndent = 10
        code.firstLineHeadIndent = 10
        let quote = NSMutableParagraphStyle()
        quote.lineSpacing = 2
        quote.paragraphSpacing = 8
        quote.headIndent = 12
        quote.firstLineHeadIndent = 12
        let item = NSMutableParagraphStyle()
        item.lineSpacing = 2
        item.paragraphSpacing = 2
        item.headIndent = 18
        item.firstLineHeadIndent = 4
        let codeBG = NSColor(name: nil, dynamicProvider: { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06)
        })
        // 系统 Markdown 只在 presentationIntent 里标出「这是标题 / 这是下一段」，字符里往往没有换行。
        // NSTextView 只认换行符，所以标题和正文会贴在同一行。块一变就补一个换行。
        var previousBlock: String?
        var closingAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: body]
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            if piece.isEmpty { continue }
            var size: CGFloat = 13
            var weight: NSFont.Weight = .regular
            var mono = false
            var italic = false
            var color = NSColor.labelColor
            var para = body
            var background: NSColor?
            if let intent = run.presentationIntent {
                let block = markdownBlockKey(intent)
                if let previousBlock, block != previousBlock, out.length > 0, !out.string.hasSuffix("\n"), !piece.hasPrefix("\n") {
                    out.append(NSAttributedString(string: "\n", attributes: closingAttrs))
                }
                previousBlock = block
                for comp in intent.components {
                    if case .header(let level) = comp.kind {
                        size = level <= 1 ? 22 : (level == 2 ? 18 : 16)
                        weight = .semibold
                        para = heading
                    } else if case .codeBlock = comp.kind {
                        mono = true
                        size = 12
                        para = code
                        background = codeBG
                    } else if case .blockQuote = comp.kind {
                        color = .secondaryLabelColor
                        para = quote
                    } else if case .listItem = comp.kind {
                        para = item
                    }
                }
            }
            if let inline = run.inlinePresentationIntent {
                if inline.contains(.code) { mono = true; size = min(size, 12); background = codeBG }
                if inline.contains(.stronglyEmphasized) { weight = .bold }
                if inline.contains(.emphasized) { italic = true }
            }
            var font = mono ? NSFont.monospacedSystemFont(ofSize: size, weight: weight) : NSFont.systemFont(ofSize: size, weight: weight)
            if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            if run.link != nil { color = .linkColor }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
            if let background { attrs[.backgroundColor] = background }
            if run.link != nil { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            closingAttrs = [.font: font, .foregroundColor: color, .paragraphStyle: para]
            out.append(NSAttributedString(string: piece, attributes: attrs))
        }
        if out.length == 0 {
            return NSAttributedString(string: source, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        }
        return out
    }
}

/// 同一段里的多次运行（普通字、粗体）块标记相同；标题和下一段不同，用来决定要不要换行。
private func markdownBlockKey(_ intent: PresentationIntent) -> String {
    intent.components.map { comp -> String in
        let kind = comp.kind
        if case .header(let level) = kind { return "h\(level)" }
        if case .paragraph = kind { return "p" }
        if case .codeBlock = kind { return "pre" }
        if case .blockQuote = kind { return "q" }
        if case .listItem(let n) = kind { return "li\(n)" }
        if case .orderedList = kind { return "ol" }
        if case .unorderedList = kind { return "ul" }
        if case .thematicBreak = kind { return "hr" }
        if case .table = kind { return "table" }
        if case .tableHeaderRow = kind { return "thead" }
        if case .tableRow(let i) = kind { return "tr\(i)" }
        if case .tableCell(let i) = kind { return "td\(i)" }
        return "x"
    }.joined(separator: "/")
}
