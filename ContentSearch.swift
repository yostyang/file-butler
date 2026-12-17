import SwiftUI
import AppKit

// MARK: - v1.1.0 纯本地文件内容搜索（⇧⌘F）
// 零第三方依赖、零后台常驻索引；流式扫描当前目录文本文件，自动跳过二进制与常见构建/依赖缓存，严格支持取消与上限保护。

struct ContentSearchReq: Identifiable {
    let id = UUID()
    let root: URL
}

struct ContentMatchLine: Identifiable, Equatable {
    let id: Int              // 行号（1-based）
    let lineNumber: Int
    let text: String         // 截断后的展示文本
    let matchOffset: Int     // 关键词在 text 中的字符偏移
    let matchLength: Int     // 关键词在 text 中的字符长度
}

struct ContentSearchHit: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    let relativePath: String
    let matches: [ContentMatchLine]
    let totalHitsInFile: Int
    let fileSize: Int64
}

struct ContentSearchOptions: Equatable {
    var caseSensitive: Bool = false
    var wholeWord: Bool = false
    var includeHidden: Bool = false
    var extensionsFilter: String = ""
    var maxFileSizeBytes: Int64 = 4 * 1024 * 1024
    var maxFiles: Int = 200
    var maxVisited: Int = 30000
    var maxMatchesPerFile: Int = 5

    var parsedExtensions: Set<String> {
        let tokens = extensionsFilter
            .lowercased()
            .split { $0 == "," || $0 == " " || $0 == ";" || $0 == "，" }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            .filter { !$0.isEmpty }
        return Set(tokens)
    }
}

struct ContentSearchStats: Equatable {
    var scannedFiles: Int = 0
    var matchedFiles: Int = 0
    var totalMatches: Int = 0
    var skippedBinaryOrLarge: Int = 0
    var truncated: Bool = false
}

enum ContentSearchEngine {
    static let skippedDirNames: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData",
        ".venv", "venv", "__pycache__", ".next", ".nuxt", "dist", "build",
        "Pods", ".gradle", ".idea", ".cache", "target", ".Trash"
    ]

    static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "ico", "icns", "psd", "ai", "raw", "dng", "cr2", "nef", "arw",
        "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "lrf", "mts", "m2ts",
        "mp3", "m4a", "wav", "flac", "aac", "ogg", "wma", "aiff",
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "pkg", "iso", "app",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers",
        "sqlite", "sqlite3", "db", "realm", "o", "a", "dylib", "so", "dll", "exe", "bin", "wasm", "class", "pyc", "ttf", "otf", "woff", "woff2", "nib", "car"
    ]

    /// 判断缓冲前 4KB 是否包含 NUL 字节（快速判定二进制文件）
    static func isLikelyBinary(_ data: Data) -> Bool {
        let limit = min(data.count, 4096)
        guard limit > 0 else { return false }
        return data.prefix(limit).contains(0)
    }

    private static func isWordChar(_ scalar: UnicodeScalar) -> Bool {
        CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
    }

    private static func isWholeWordMatch(in line: String, range: Range<String.Index>) -> Bool {
        if range.lowerBound > line.startIndex {
            let prev = line.index(before: range.lowerBound)
            if let sc = line[prev].unicodeScalars.last, isWordChar(sc) { return false }
        }
        if range.upperBound < line.endIndex {
            if let sc = line[range.upperBound].unicodeScalars.first, isWordChar(sc) { return false }
        }
        return true
    }

    /// 在单个文件的文本中查找匹配行（保留上下文截断与命中偏移）
    static func matchText(_ text: String, query: String, options: ContentSearchOptions) -> (lines: [ContentMatchLine], totalHits: Int) {
        guard !query.isEmpty else { return ([], 0) }
        let compareOpts: String.CompareOptions = options.caseSensitive ? [] : [.caseInsensitive]
        var matches: [ContentMatchLine] = []
        var totalHits = 0
        var lineNo = 0

        text.enumerateLines { rawLine, stop in
            lineNo += 1
            var searchStart = rawLine.startIndex
            var firstHitInLine: Range<String.Index>?
            while searchStart < rawLine.endIndex,
                  let r = rawLine.range(of: query, options: compareOpts, range: searchStart..<rawLine.endIndex) {
                if !options.wholeWord || isWholeWordMatch(in: rawLine, range: r) {
                    totalHits += 1
                    if firstHitInLine == nil { firstHitInLine = r }
                }
                searchStart = r.upperBound
            }
            if let hit = firstHitInLine, matches.count < options.maxMatchesPerFile {
                let (snippet, offset, len) = buildSnippet(line: rawLine, hit: hit)
                matches.append(ContentMatchLine(id: lineNo, lineNumber: lineNo, text: snippet, matchOffset: offset, matchLength: len))
            }
        }
        return (matches, totalHits)
    }

    /// 截取单行展示片段（过长压缩行自动围绕命中词裁剪，防止超长单行卡顿 UI）
    private static func buildSnippet(line: String, hit: Range<String.Index>, maxChars: Int = 140) -> (String, Int, Int) {
        let trimmedLead = line.prefix(while: { $0 == " " || $0 == "\t" })
        let leadCount = trimmedLead.count
        let hitStart = line.distance(from: line.startIndex, to: hit.lowerBound)
        let hitLen = line.distance(from: hit.lowerBound, to: hit.upperBound)
        let totalLen = line.count

        if totalLen - leadCount <= maxChars {
            let trimmed = String(line.dropFirst(leadCount))
            let off = max(0, hitStart - leadCount)
            return (trimmed, off, min(hitLen, max(0, trimmed.count - off)))
        }

        let contextBefore = 40
        let winStart = max(0, hitStart - contextBefore)
        let winEnd = min(totalLen, winStart + maxChars)
        let sIdx = line.index(line.startIndex, offsetBy: winStart)
        let eIdx = line.index(line.startIndex, offsetBy: winEnd)
        var body = String(line[sIdx..<eIdx])
        var offset = hitStart - winStart
        if winStart > 0 { body = "…" + body; offset += 1 }
        if winEnd < totalLen { body += "…" }
        return (body, max(0, offset), min(hitLen, max(0, body.count - offset)))
    }

    /// 同步执行目录内容搜索（在后台队列调用），通过回调分批回报命中结果
    @discardableResult
    static func search(
        root: URL,
        query: String,
        options: ContentSearchOptions,
        token: CancelToken,
        onBatch: @escaping ([ContentSearchHit], ContentSearchStats) -> Void
    ) -> ContentSearchStats {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return ContentSearchStats() }

        let fm = FileManager.default
        let resolvedRoot = root.standardizedFileURL
        let rootPath = resolvedRoot.path
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        let exts = options.parsedExtensions

        var enumOpts: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !options.includeHidden { enumOpts.insert(.skipsHiddenFiles) }

        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isPackageKey, .fileSizeKey, .isSymbolicLinkKey]
        guard let enumerator = fm.enumerator(at: resolvedRoot, includingPropertiesForKeys: keys, options: enumOpts, errorHandler: { _, _ in true }) else {
            return ContentSearchStats()
        }

        var stats = ContentSearchStats()
        var pendingBatch: [ContentSearchHit] = []
        var lastFlush = Date()
        var visited = 0

        while let url = enumerator.nextObject() as? URL {
            if token.isCancelled { break }
            visited += 1
            if visited > options.maxVisited || stats.matchedFiles >= options.maxFiles {
                stats.truncated = true
                break
            }

            let rv = try? url.resourceValues(forKeys: Set(keys))
            if rv?.isSymbolicLink == true { continue }

            let isDir = (rv?.isDirectory == true) && (rv?.isPackage != true)
            if isDir {
                if skippedDirNames.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }

            let ext = url.pathExtension.lowercased()
            if !exts.isEmpty {
                if !exts.contains(ext) { continue }
            } else if binaryExtensions.contains(ext) {
                stats.skippedBinaryOrLarge += 1
                continue
            }

            let fileSize = Int64(rv?.fileSize ?? 0)
            if fileSize <= 0 || fileSize > options.maxFileSizeBytes {
                if fileSize > options.maxFileSizeBytes { stats.skippedBinaryOrLarge += 1 }
                continue
            }

            guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { continue }
            if isLikelyBinary(data) {
                stats.skippedBinaryOrLarge += 1
                continue
            }
            stats.scannedFiles += 1

            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { continue }
            let (lines, totalHits) = matchText(text, query: q, options: options)
            if !lines.isEmpty {
                let stdURL = url.standardizedFileURL
                let rel = stdURL.path.hasPrefix(rootPrefix) ? String(stdURL.path.dropFirst(rootPrefix.count)) : stdURL.lastPathComponent
                let hit = ContentSearchHit(url: stdURL, relativePath: rel, matches: lines, totalHitsInFile: totalHits, fileSize: fileSize)
                stats.matchedFiles += 1
                stats.totalMatches += totalHits
                pendingBatch.append(hit)
            }

            if pendingBatch.count >= 12 || Date().timeIntervalSince(lastFlush) >= 0.08 {
                if !pendingBatch.isEmpty {
                    let out = pendingBatch
                    pendingBatch.removeAll(keepingCapacity: true)
                    let snap = stats
                    onBatch(out, snap)
                }
                lastFlush = Date()
            }
        }

        if !token.isCancelled && !pendingBatch.isEmpty {
            onBatch(pendingBatch, stats)
        }
        return stats
    }
}

// MARK: - 文件内容搜索弹窗（⇧⌘F）

struct ContentSearchSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    let root: URL
    let showHidden: Bool

    @State private var query = ""
    @State private var caseSensitive = false
    @State private var wholeWord = false
    @State private var includeHidden = false
    @State private var extensionsFilter = ""
    @State private var hits: [ContentSearchHit] = []
    @State private var stats = ContentSearchStats()
    @State private var searching = false
    @State private var selectedID: URL?
    @State private var token = CancelToken()
    @State private var debounceWork: DispatchWorkItem?
    @FocusState private var queryFocused: Bool

    private var selectedHit: ContentSearchHit? {
        if let id = selectedID, let h = hits.first(where: { $0.id == id }) { return h }
        return hits.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            searchBar
            Divider()
            resultBody
            Divider()
            footerBar
        }
        .frame(width: 820, height: 560)
        .onAppear {
            includeHidden = showHidden
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { queryFocused = true }
        }
        .onDisappear { cancelSearch() }
        .onChange(of: query) { _ in scheduleSearch() }
        .onChange(of: caseSensitive) { _ in scheduleSearch(immediate: true) }
        .onChange(of: wholeWord) { _ in scheduleSearch(immediate: true) }
        .onChange(of: includeHidden) { _ in scheduleSearch(immediate: true) }
        .onChange(of: extensionsFilter) { _ in scheduleSearch() }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(accentGrad)
            VStack(alignment: .leading, spacing: 2) {
                Text("文件内容搜索").font(.system(size: 14, weight: .semibold))
                Text(root.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text("纯本地离线 · 自动跳过二进制与构建缓存")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("输入要查找的文件正文关键词…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($queryFocused)
                    .onSubmit { scheduleSearch(immediate: true) }
                if !query.isEmpty {
                    Button { query = ""; clearResults() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15), lineWidth: 1))

            Toggle("Aa", isOn: $caseSensitive)
                .toggleStyle(.button).controlSize(.small)
                .help("区分大小写")
            Toggle("全词", isOn: $wholeWord)
                .toggleStyle(.button).controlSize(.small)
                .help("仅匹配完整单词")
            Toggle("隐藏", isOn: $includeHidden)
                .toggleStyle(.button).controlSize(.small)
                .help("包含隐藏文件（仍跳过 .git 等缓存目录）")

            TextField("扩展名如 swift,md", text: $extensionsFilter)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 130)
                .help("留空搜索所有文本文件；可用逗号分隔扩展名")

            if searching {
                Button("停止") { cancelSearch() }.controlSize(.small)
            } else {
                Button("搜索") { scheduleSearch(immediate: true) }
                    .controlSize(.small)
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.primary.opacity(0.02))
    }

    private var resultBody: some View {
        HSplitView {
            // 左侧：命中文件列表
            Group {
                if hits.isEmpty {
                    VStack(spacing: 8) {
                        if searching {
                            ProgressView("正在流式扫描文本文件…").controlSize(.small)
                        } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Image(systemName: "doc.text.magnifyingglass").font(.system(size: 32)).foregroundStyle(.tertiary)
                            Text("输入关键词立即搜索当前文件夹正文").font(.callout).foregroundStyle(.secondary)
                            Text("支持源码、Markdown、JSON、CSV、日志与配置文件").font(.caption).foregroundStyle(.tertiary)
                        } else {
                            Image(systemName: "magnifyingglass").font(.system(size: 28)).foregroundStyle(.tertiary)
                            Text("没有找到包含「\(query)」的文件").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(hits, selection: $selectedID) { hit in
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: hit.url.path))
                                .resizable().frame(width: 16, height: 16)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hit.url.lastPathComponent)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle)
                                Text(hit.relativePath)
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 4)
                            Text("\(hit.totalHitsInFile)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(accentA.opacity(0.15)))
                                .foregroundStyle(accentA)
                        }
                        .padding(.vertical, 2)
                        .tag(hit.id)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { revealInApp(hit.url) }
                        .onTapGesture { selectedID = hit.id }
                    }
                    .listStyle(.inset)
                }
            }
            .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)

            // 右侧：命中行上下文与快捷操作
            Group {
                if let hit = selectedHit {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 8) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: hit.url.path))
                                .resizable().frame(width: 18, height: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(hit.url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text("\(hit.relativePath) · \(fmtBytes(hit.fileSize)) · 共 \(hit.totalHitsInFile) 处命中")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button("定位") { revealInApp(hit.url) }.controlSize(.small).help("在文件管家中打开所在目录并选中该文件")
                            if let ed = app.detectedCodeEditors.first {
                                Button(ed.name) { app.openInEditor(hit.url, bundleID: ed.bundleID) }.controlSize(.small)
                            } else {
                                Button("打开") { NSWorkspace.shared.open(hit.url) }.controlSize(.small)
                            }
                            Button { NSWorkspace.shared.activateFileViewerSelecting([hit.url]) } label: {
                                Image(systemName: "arrow.up.forward.app")
                            }.controlSize(.small).help("在访达中显示")
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Color.primary.opacity(0.03))
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(hit.matches) { line in
                                    HStack(alignment: .top, spacing: 10) {
                                        Text("\(line.lineNumber)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 42, alignment: .trailing)
                                        highlightedLine(line)
                                            .font(.system(size: 12, design: .monospaced))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, 10).padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                                }
                                if hit.totalHitsInFile > hit.matches.count {
                                    Text("还有 \(hit.totalHitsInFile - hit.matches.count) 处命中未展开，可点击右上角定位或打开查看全文。")
                                        .font(.caption).foregroundStyle(.secondary)
                                        .padding(.top, 2)
                                }
                            }
                            .padding(12)
                        }
                    }
                } else {
                    VStack(spacing: 6) {
                        Text("选择左侧文件查看命中行上下文").font(.callout).foregroundStyle(.secondary)
                        Text("双击文件可直接跳转到该目录并选中").font(.caption).foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 340)
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if searching { ProgressView().controlSize(.small) }
            Text("已扫描 \(stats.scannedFiles) 个文本文件 · 命中 \(stats.matchedFiles) 个文件（共 \(stats.totalMatches) 处）")
                .font(.caption).foregroundStyle(.secondary)
            if stats.skippedBinaryOrLarge > 0 {
                Text("已跳过 \(stats.skippedBinaryOrLarge) 个二进制/大文件")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            if stats.truncated {
                Text("结果已达上限（200 文件）").font(.caption).foregroundStyle(.orange)
            }
            Spacer()
            if let hit = selectedHit {
                Button("拷贝路径") { copyPaths([hit.url]) }.controlSize(.small).buttonStyle(.borderless)
            }
        }
        .padding(.horizontal, 16).frame(height: 32)
    }

    private func highlightedLine(_ line: ContentMatchLine) -> Text {
        let s = line.text
        let count = s.count
        let start = max(0, min(line.matchOffset, count))
        let end = max(start, min(start + line.matchLength, count))
        let i0 = s.index(s.startIndex, offsetBy: start)
        let i1 = s.index(s.startIndex, offsetBy: end)
        let pre = String(s[..<i0])
        let mid = String(s[i0..<i1])
        let post = String(s[i1...])
        return Text(pre) + Text(mid).bold().foregroundColor(accentA) + Text(post)
    }

    private func revealInApp(_ url: URL) {
        dismiss()
        DispatchQueue.main.async {
            app.go(url)
            if !app.showPreview { app.showPreview = true }
        }
    }

    private func clearResults() {
        cancelSearch()
        hits = []
        stats = ContentSearchStats()
        selectedID = nil
    }

    private func cancelSearch() {
        debounceWork?.cancel()
        debounceWork = nil
        token.cancel()
        searching = false
    }

    private func scheduleSearch(immediate: Bool = false) {
        debounceWork?.cancel()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { clearResults(); return }

        let work = DispatchWorkItem { startSearch(query: q) }
        debounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0 : 0.22), execute: work)
    }

    private func startSearch(query q: String) {
        token.cancel()
        let tok = CancelToken()
        token = tok
        hits = []
        stats = ContentSearchStats()
        selectedID = nil
        searching = true

        var opts = ContentSearchOptions()
        opts.caseSensitive = caseSensitive
        opts.wholeWord = wholeWord
        opts.includeHidden = includeHidden
        opts.extensionsFilter = extensionsFilter
        let targetRoot = root

        DispatchQueue.global(qos: .userInitiated).async {
            let finalStats = ContentSearchEngine.search(root: targetRoot, query: q, options: opts, token: tok) { batch, partialStats in
                DispatchQueue.main.async {
                    guard !tok.isCancelled else { return }
                    hits.append(contentsOf: batch)
                    stats = partialStats
                    if selectedID == nil { selectedID = hits.first?.id }
                }
            }
            DispatchQueue.main.async {
                guard !tok.isCancelled else { return }
                stats = finalStats
                searching = false
                if selectedID == nil { selectedID = hits.first?.id }
            }
        }
    }
}
