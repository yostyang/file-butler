import SwiftUI
import AppKit
import CryptoKit
import UniformTypeIdentifiers

struct FileTypeStat: Identifiable {
    let id: String
    let name: String
    let symbol: String
    let bytes: Int64
    let count: Int
}

struct DuplicateGroup: Identifiable {
    let id: String
    let size: Int64
    var urls: [URL]
    var reclaimable: Int64 { size * Int64(max(0, urls.count - 1)) }
}

struct DevCacheHit: Identifiable, Equatable {
    var id: String { url.standardizedFileURL.path }
    let url: URL
    let category: String
    let label: String
    let symbol: String
    let size: Int64
    let files: Int
}

/// 识别常见 AI 模型缓存与开发构建产物目录（纯路径与邻近标记文件匹配，零额外扫描开销）
func detectDevCacheKind(_ u: URL) -> (category: String, label: String, symbol: String)? {
    let name = u.lastPathComponent
    let lower = name.lowercased()
    let path = u.standardizedFileURL.path
    let lowerPath = path.lowercased()

    // 1. AI 本地模型与推理缓存
    if lower == "huggingface" && lowerPath.contains("/.cache/") { return ("AI 模型缓存", "HuggingFace 缓存", "cpu") }
    if lower == ".ollama" || lowerPath.hasSuffix("/.ollama/models") { return ("AI 模型缓存", "Ollama 本地模型", "cpu") }
    if lower == ".lmstudio" || lowerPath.hasSuffix("/.cache/lm-studio") { return ("AI 模型缓存", "LM Studio 模型缓存", "cpu") }
    if (lower == "torch" || lower == "whisper" || lower == "ms-playwright") && (lowerPath.contains("/.cache/") || lowerPath.contains("/caches/")) {
        return ("AI / 自动化缓存", "\(name) 缓存", "cpu")
    }

    // 2. 前端与包管理依赖
    if name == "node_modules" { return ("前端依赖", "Node.js 依赖 (node_modules)", "shippingbox") }
    if name == ".next" || name == ".nuxt" || name == ".turbo" || name == ".parcel-cache" || name == ".vite" {
        return ("前端构建缓存", "\(name) 构建缓存", "bolt.horizontal")
    }
    if lower == ".pnpm-store" || lower == ".npm" || lower == ".yarn" {
        return ("包管理器缓存", "\(name) 离线缓存", "shippingbox")
    }

    // 3. Apple / Xcode / Swift 构建缓存
    if name == "DerivedData" { return ("Xcode 构建缓存", "Xcode DerivedData", "hammer") }
    if name == ".build" {
        let parent = u.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parent.appendingPathComponent("Package.swift").path) {
            return ("Swift 构建缓存", "SwiftPM .build 产物", "hammer")
        }
    }
    if name == "Pods" {
        let parent = u.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parent.appendingPathComponent("Podfile").path) {
            return ("iOS/macOS 依赖", "CocoaPods (Pods)", "shippingbox")
        }
    }

    // 4. Python / Rust / JVM 开发环境与构建目录
    if name == "__pycache__" || name == ".pytest_cache" || name == ".mypy_cache" || name == ".ruff_cache" {
        return ("Python 缓存", "Python 字节码/测试缓存 (\(name))", "terminal")
    }
    if name == ".venv" || name == "venv" {
        if FileManager.default.fileExists(atPath: u.appendingPathComponent("pyvenv.cfg").path) {
            return ("Python 环境", "Python 虚拟环境 (\(name))", "terminal")
        }
    }
    if name == "target" {
        let parent = u.deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: parent.appendingPathComponent("Cargo.toml").path) {
            return ("Rust 构建缓存", "Cargo target 构建产物", "hammer")
        }
        if FileManager.default.fileExists(atPath: parent.appendingPathComponent("pom.xml").path) {
            return ("Java 构建缓存", "Maven target 构建产物", "hammer")
        }
    }
    if name == ".gradle" { return ("JVM 构建缓存", "Gradle 缓存 (.gradle)", "hammer") }
    return nil
}

func fileCategory(for u: URL) -> (String, String) {
    let ext = u.pathExtension.lowercased()
    if ext == "lrf" { return ("视频", "film") }
    if ext == "zip" || ext == "rar" || ext == "7z" || ext == "tar" || ext == "gz" || ext == "dmg" || ext == "pkg" { return ("压缩包与镜像", "doc.zipper") }
    if RichPreviewKind.codeExts[ext] != nil { return ("代码与配置", "chevron.left.forwardslash.chevron.right") }
    if let t = UTType(filenameExtension: ext) {
        if t.conforms(to: .movie) || t.conforms(to: .video) { return ("视频", "film") }
        if t.conforms(to: .image) { return ("图片", "photo") }
        if t.conforms(to: .audio) { return ("音频", "waveform") }
        if t.conforms(to: .pdf) || t.conforms(to: .text) || t.conforms(to: .spreadsheet) || t.conforms(to: .presentation) { return ("文稿与 PDF", "doc.text") }
    }
    return ("其他", "doc")
}

/// 头部 4KB + 尾部 4KB 抽样哈希：极速排除不同内容的大文件
func quickSampleHash(_ u: URL, fileSize: Int64) -> String? {
    guard let fh = try? FileHandle(forReadingFrom: u) else { return nil }
    defer { try? fh.close() }
    var h = SHA256()
    let head = fh.readData(ofLength: 4096)
    h.update(data: head)
    if fileSize > 8192 {
        try? fh.seek(toOffset: UInt64(fileSize - 4096))
        let tail = fh.readData(ofLength: 4096)
        h.update(data: tail)
    }
    return h.finalize().map { String(format: "%02x", $0) }.joined()
}

/// 流式全文件 SHA-256（64KB 分块，大视频不占内存）
func fullFileSHA256(_ u: URL, isCancelled: () -> Bool) -> String? {
    guard let fh = try? FileHandle(forReadingFrom: u) else { return nil }
    defer { try? fh.close() }
    var h = SHA256()
    while true {
        if isCancelled() { return nil }
        let chunk = fh.readData(ofLength: 64 * 1024)
        if chunk.isEmpty { break }
        h.update(data: chunk)
    }
    return h.finalize().map { String(format: "%02x", $0) }.joined()
}

/// 两阶段重复文件检测：同大小 → 头尾 4KB 抽样 → 全文件 SHA-256
func findDuplicateGroups(_ bySize: [Int64: [URL]], isCancelled: () -> Bool) -> [DuplicateGroup] {
    let candidates = bySize.filter { $0.key >= 4096 && $0.value.count >= 2 }
        .sorted { ($0.key * Int64($0.value.count - 1)) > ($1.key * Int64($1.value.count - 1)) }
    var out: [DuplicateGroup] = []
    for (sz, urls) in candidates {
        if isCancelled() { break }
        var bySample: [String: [URL]] = [:]
        for u in urls {
            if isCancelled() { return out }
            if let s = quickSampleHash(u, fileSize: sz) { bySample[s, default: []].append(u) }
        }
        for (_, sampleGroup) in bySample where sampleGroup.count >= 2 {
            var byFull: [String: [URL]] = [:]
            for u in sampleGroup {
                if isCancelled() { return out }
                if let f = fullFileSHA256(u, isCancelled: isCancelled) { byFull[f, default: []].append(u) }
            }
            for (digest, dupURLs) in byFull where dupURLs.count >= 2 {
                out.append(DuplicateGroup(id: digest, size: sz, urls: dupURLs.sorted { $0.path < $1.path }))
            }
        }
    }
    return out.sorted { $0.reclaimable > $1.reclaimable }
}

final class SizeNode: Identifiable {
    let id = UUID(); let url: URL; let name: String; let isDir: Bool
    var size: Int64 = 0, files = 0, isAggregate = false
    var children: [SizeNode] = []
    weak var parent: SizeNode?
    init(url: URL, name: String, isDir: Bool) { self.url = url; self.name = name; self.isDir = isDir }
}

final class SizeScanner: ObservableObject {
    @Published var root: SizeNode?
    @Published var scanning = false
    @Published var scannedFiles = 0
    @Published var scannedBytes: Int64 = 0
    @Published var currentPath = ""
    @Published var largestURL: URL?
    @Published var largestSize: Int64 = 0
    @Published var wasCancelled = false
    @Published var typeBreakdown: [FileTypeStat] = []
    @Published var devCaches: [DevCacheHit] = []
    @Published var duplicates: [DuplicateGroup] = []
    @Published var scanningDuplicates = false
    @Published var duplicatesScanned = false
    private var filesBySize: [Int64: [URL]] = [:]
    private let cancelLock = NSLock()
    private var _cancelled = false
    private var cancelled: Bool {
        get { cancelLock.lock(); defer { cancelLock.unlock() }; return _cancelled }
        set { cancelLock.lock(); _cancelled = newValue; cancelLock.unlock() }
    }
    static let skip: Set<String> = ["/System/Volumes", "/Volumes", "/dev", "/private/var/vm", "/net", "/home"]

    func cancel() { cancelled = true }
    func start(_ url: URL) {
        cancelled = false; scanning = true; root = nil; scannedFiles = 0; scannedBytes = 0; wasCancelled = false
        typeBreakdown = []; devCaches = []; duplicates = []; scanningDuplicates = false; duplicatesScanned = false; filesBySize = [:]
        DispatchQueue.global(qos: .userInitiated).async {
            var count = 0, bytes: Int64 = 0, lastTick = Date()
            var largest: (URL, Int64)?
            var catStats: [String: (symbol: String, bytes: Int64, count: Int)] = [:]
            var cacheFound: [DevCacheHit] = []
            var bySize: [Int64: [URL]] = [:]
            let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]
            let keySet = Set(keys)
            func scan(_ u: URL, _ parent: SizeNode?, insideCache: Bool) -> SizeNode {
                let node = SizeNode(url: u, name: u.lastPathComponent.isEmpty ? u.path : u.lastPathComponent, isDir: true); node.parent = parent
                if self.cancelled || (parent != nil && SizeScanner.skip.contains(u.path)) { return node }
                let matchedCache = (!insideCache && parent != nil) ? detectDevCacheKind(u) : nil
                let childInsideCache = insideCache || (matchedCache != nil)
                guard let list = try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: keys, options: []) else { return node }
                var files: [SizeNode] = []
                for var c in list {
                    if self.cancelled { break }
                    let v = try? c.resourceValues(forKeys: keySet)
                    c.removeAllCachedResourceValues()
                    if v?.isSymbolicLink == true { continue }
                    if v?.isDirectory == true {
                        let ch = scan(c, node, insideCache: childInsideCache); node.size += ch.size; node.files += ch.files; node.children.append(ch)
                    } else {
                        let s = Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? v?.fileSize ?? 0)
                        let f = SizeNode(url: c, name: c.lastPathComponent, isDir: false); f.size = s; f.files = 1; f.parent = node
                        files.append(f); node.size += s; node.files += 1; count += 1; bytes += s
                        if s > (largest?.1 ?? -1) { largest = (c, s) }
                        let cat = fileCategory(for: c)
                        var prev = catStats[cat.0] ?? (cat.1, 0, 0)
                        prev.bytes += s; prev.count += 1
                        catStats[cat.0] = prev
                        let logicalSize = Int64(v?.fileSize ?? 0)
                        if logicalSize >= 4096 { bySize[logicalSize, default: []].append(c) }
                    }
                }
                if let mc = matchedCache, node.size > 0 {
                    cacheFound.append(DevCacheHit(url: u, category: mc.category, label: mc.label, symbol: mc.symbol, size: node.size, files: node.files))
                }
                files.sort { $0.size > $1.size }
                if files.count > 40 {
                    let rest = files[40...]
                    let agg = SizeNode(url: u, name: "其他 \(rest.count) 个文件", isDir: false)
                    agg.isAggregate = true; agg.size = rest.reduce(0) { $0 + $1.size }; agg.files = rest.count; agg.parent = node
                    files = Array(files[..<40]) + [agg]
                }
                node.children += files
                node.children.sort { $0.size > $1.size }
                if Date().timeIntervalSince(lastTick) > 0.15 {
                    lastTick = Date(); let cc = count, bb = bytes, p = u.path
                    DispatchQueue.main.async { self.scannedFiles = cc; self.scannedBytes = bb; self.currentPath = p }
                }
                return node
            }
            let rootHit = detectDevCacheKind(url)
            let r = scan(url, nil, insideCache: rootHit != nil)
            if let rh = rootHit, r.size > 0 {
                cacheFound.append(DevCacheHit(url: url, category: rh.category, label: rh.label, symbol: rh.symbol, size: r.size, files: r.files))
            }
            cacheFound.sort { $0.size > $1.size }
            let stats = catStats.map { FileTypeStat(id: $0.key, name: $0.key, symbol: $0.value.symbol, bytes: $0.value.bytes, count: $0.value.count) }
                .sorted { $0.bytes > $1.bytes }
            DispatchQueue.main.async {
                self.wasCancelled = self.cancelled; self.scanning = false; self.root = r
                self.scannedFiles = count; self.scannedBytes = bytes
                self.largestURL = largest?.0; self.largestSize = largest?.1 ?? 0
                self.typeBreakdown = stats
                self.devCaches = cacheFound
                self.filesBySize = bySize
            }
        }
    }
    func scanDuplicates() {
        guard !scanningDuplicates else { return }
        let snap = filesBySize
        cancelled = false
        scanningDuplicates = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = findDuplicateGroups(snap, isCancelled: { self.cancelled })
            DispatchQueue.main.async {
                self.duplicates = found
                self.scanningDuplicates = false
                self.duplicatesScanned = true
            }
        }
    }
}

let sizePalette: [Color] = [Color(red: 0.42, green: 0.36, blue: 0.98), Color(red: 0.18, green: 0.70, blue: 0.96), Color(red: 0.55, green: 0.35, blue: 0.90),
                            Color(red: 0.20, green: 0.80, blue: 0.75), Color(red: 0.95, green: 0.55, blue: 0.30), Color(red: 0.92, green: 0.40, blue: 0.60),
                            Color(red: 0.45, green: 0.75, blue: 0.35), Color(red: 0.95, green: 0.75, blue: 0.25), Color(red: 0.30, green: 0.50, blue: 0.95)]
func colorFor(_ n: SizeNode, _ i: Int) -> Color { n.isDir ? sizePalette[i % sizePalette.count] : Color.gray.opacity(0.55) }

struct SizeAnalysisView: View {
    enum Tab: String, CaseIterable { case folders = "文件夹占用", types = "按类型", caches = "开发/AI缓存", duplicates = "重复文件" }
    let rootURL: URL
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    @StateObject var scanner = SizeScanner()
    @State var current: SizeNode?
    @State var rev = 0
    @State var tab: Tab = .folders

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "chart.pie.fill").font(.title2).foregroundStyle(accentGrad)
                VStack(alignment: .leading, spacing: 2) {
                    Text("空间分析").font(.title3.bold())
                    Text(rootURL.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                if scanner.root != nil && !scanner.scanning {
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 336)
                    .onChange(of: tab) { newTab in
                        if newTab == .duplicates && !scanner.duplicatesScanned && !scanner.scanningDuplicates {
                            scanner.scanDuplicates()
                        }
                    }
                }
                if scanner.scanning { Button("取消扫描") { scanner.cancel() } }
                else { Button("重新扫描") { current = nil; tab = .folders; scanner.start(rootURL) } }
                Button("完成") { scanner.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(16)
            Divider()
            if scanner.scanning {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text("已扫描 \(scanner.scannedFiles) 个文件 · \(fmtBytes(scanner.scannedBytes))").font(.headline).monospacedDigit()
                    Text(scanner.currentPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(maxWidth: 600)
                    Button("取消扫描") { scanner.cancel() }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let root = scanner.root {
                let node = current ?? root
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        stat("总大小", fmtBytes(root.size))
                        stat("文件数", "\(root.files)")
                        stat("最大文件", scanner.largestURL.map { "\($0.lastPathComponent)（\(fmtBytes(scanner.largestSize))）" } ?? "--")
                    }.padding(.horizontal, 16).padding(.vertical, 10)
                    if scanner.wasCancelled { Text("扫描已取消，以下是部分结果。").font(.caption).foregroundStyle(.orange) }
                    if tab == .folders {
                        breadcrumb(node).padding(.horizontal, 16).padding(.bottom, 6)
                        Divider()
                        HStack(spacing: 0) {
                            SunburstView(node: node, rev: rev) { n in drill(n) }.frame(width: 320).padding(12)
                            Divider()
                            list(node)
                        }
                    } else if tab == .types {
                        Divider()
                        typeBreakdownView(total: max(1, root.size))
                    } else if tab == .caches {
                        Divider()
                        devCachesView
                    } else {
                        Divider()
                        duplicatesView
                    }
                }.id(rev)
            } else { Spacer() }
        }
        .frame(width: 900, height: 620)
        .onAppear { scanner.start(rootURL) }
        .onDisappear { scanner.cancel() }
    }

    func typeBreakdownView(total: Int64) -> some View {
        List {
            ForEach(Array(scanner.typeBreakdown.enumerated()), id: \.element.id) { i, st in
                let frac = Double(st.bytes) / Double(total)
                HStack(spacing: 12) {
                    Image(systemName: st.symbol).font(.system(size: 16)).foregroundStyle(sizePalette[i % sizePalette.count]).frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(st.name).font(.system(size: 13, weight: .medium))
                            Text("\(st.count) 个文件").font(.caption).foregroundStyle(.secondary)
                        }
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.07))
                                Capsule().fill(sizePalette[i % sizePalette.count]).frame(width: max(3, g.size.width * frac))
                            }
                        }.frame(height: 6)
                    }
                    Text(String(format: "%.1f%%", frac * 100)).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                    Text(fmtBytes(st.bytes)).font(.system(size: 13, weight: .semibold)).monospacedDigit().frame(width: 88, alignment: .trailing)
                }
                .padding(.vertical, 4)
            }
        }.listStyle(.inset)
    }

    var devCachesView: some View {
        VStack(spacing: 0) {
            if scanner.devCaches.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "sparkles").font(.system(size: 32)).foregroundStyle(.green)
                    Text("当前目录下未发现常见 AI 模型或开发构建缓存（DerivedData / node_modules / .ollama / HuggingFace / .venv / target 等）")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 32)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let totalCache = scanner.devCaches.reduce(Int64(0)) { $0 + $1.size }
                HStack {
                    Text("识别到 \(scanner.devCaches.count) 处开发与 AI 缓存目录，共占用 \(fmtBytes(totalCache))（移入废纸篓后支持 ⌥⌘Z 撤销）")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 16).padding(.vertical, 8)
                Divider()
                List {
                    ForEach(scanner.devCaches) { hit in
                        HStack(spacing: 12) {
                            Image(systemName: hit.symbol).font(.system(size: 16)).foregroundStyle(accentA).frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(hit.label).font(.system(size: 13, weight: .semibold))
                                    Text(hit.category).font(.caption2)
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(accentA.opacity(0.12)))
                                        .foregroundStyle(accentA)
                                    Text("\(hit.files) 个文件").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(hit.url.path).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(fmtBytes(hit.size)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                            Button("定位") {
                                scanner.cancel(); dismiss()
                                app.go(hit.url.deletingLastPathComponent()); app.activeTab.selection = [hit.url.standardizedFileURL]
                            }.buttonStyle(.link).font(.caption)
                            Button("移到废纸篓") {
                                app.trash([hit.url]) { ok in
                                    guard ok else { return }
                                    scanner.devCaches.removeAll { $0.id == hit.id }
                                    rev += 1
                                }
                            }.controlSize(.small)
                        }
                        .padding(.vertical, 4)
                    }
                }.listStyle(.inset)
            }
        }
    }

    var duplicatesView: some View {
        VStack(spacing: 0) {
            if scanner.scanningDuplicates {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("正在按文件大小与 SHA-256 校验查找重复文件…").font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if scanner.duplicates.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").font(.system(size: 32)).foregroundStyle(.green)
                    Text("没有找到内容完全相同的重复文件（≥ 4 KB）").foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let totalReclaim = scanner.duplicates.reduce(Int64(0)) { $0 + $1.reclaimable }
                HStack {
                    Text("共找到 \(scanner.duplicates.count) 组重复文件，可释放约 \(fmtBytes(totalReclaim))").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("重新检测") { scanner.scanDuplicates() }.controlSize(.small)
                }.padding(.horizontal, 16).padding(.vertical, 8)
                Divider()
                List {
                    ForEach(scanner.duplicates) { grp in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("\(grp.urls.first?.lastPathComponent ?? "")").font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                Text("· \(grp.urls.count) 份 · 每份 \(fmtBytes(grp.size)) · 可释放 \(fmtBytes(grp.reclaimable))")
                                    .font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("保留首份，其余移到废纸篓") {
                                    let extras = Array(grp.urls.dropFirst())
                                    app.trash(extras) { ok in
                                        if ok { scanner.duplicates.removeAll { $0.id == grp.id } }
                                    }
                                }.controlSize(.small)
                            }
                            ForEach(Array(grp.urls.enumerated()), id: \.offset) { idx, u in
                                HStack(spacing: 6) {
                                    Text(idx == 0 ? "保留" : "重复").font(.caption2)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(idx == 0 ? Color.green.opacity(0.15) : Color.orange.opacity(0.15)))
                                        .foregroundStyle(idx == 0 ? .green : .orange)
                                    Text(u.path).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Button("定位") {
                                        scanner.cancel(); dismiss()
                                        app.go(u.deletingLastPathComponent()); app.activeTab.selection = [u.standardizedFileURL]
                                    }.buttonStyle(.link).font(.caption)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }.listStyle(.inset)
            }
        }
    }

    func drill(_ n: SizeNode) { if n.isDir && !n.children.isEmpty { current = n } }

    func stat(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(k).font(.caption).foregroundStyle(.secondary)
            Text(v).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    func breadcrumb(_ node: SizeNode) -> some View {
        var chain: [SizeNode] = []; var n: SizeNode? = node
        while let x = n { chain.insert(x, at: 0); n = x.parent }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(chain.enumerated()), id: \.element.id) { i, c in
                    if i > 0 { Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(.tertiary) }
                    Button(c.name) { current = c }.buttonStyle(.plain).font(.system(size: 12, weight: c === node ? .semibold : .regular))
                        .foregroundStyle(c === node ? AnyShapeStyle(accentA) : AnyShapeStyle(.primary))
                }
            }
        }
    }

    func list(_ node: SizeNode) -> some View {
        List {
            ForEach(Array(node.children.enumerated()), id: \.element.id) { i, c in
                let frac = node.size > 0 ? Double(c.size) / Double(node.size) : 0
                HStack(spacing: 10) {
                    Image(nsImage: c.isAggregate ? NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil)! : NSWorkspace.shared.icon(forFile: c.url.path))
                        .resizable().frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(c.name).lineLimit(1).truncationMode(.middle)
                            if c.isDir { Text("\(c.files) 个文件").font(.caption2).foregroundStyle(.secondary) }
                        }
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.07))
                                Capsule().fill(colorFor(c, i)).frame(width: max(2, g.size.width * frac))
                            }
                        }.frame(height: 5)
                    }
                    Text(String(format: "%.1f%%", frac * 100)).font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 52, alignment: .trailing)
                    Text(fmtBytes(c.size)).font(.system(size: 12, weight: .medium)).monospacedDigit().frame(width: 80, alignment: .trailing)
                    if c.isDir && !c.children.isEmpty { Image(systemName: "chevron.right").foregroundStyle(.tertiary) } else { Color.clear.frame(width: 8) }
                }
                .padding(.vertical, 3).contentShape(Rectangle())
                .onTapGesture { drill(c) }
                .contextMenu {
                    if !c.isAggregate {
                        if c.isDir && !c.children.isEmpty { Button("进入") { drill(c) } }
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([c.url]) }
                        Button("在文件管家中定位") { scanner.cancel(); dismiss(); app.go(c.url.deletingLastPathComponent()); app.activeTab.selection = [c.url.standardizedFileURL] }
                        Button("拷贝路径") { copyPaths([c.url]) }
                        Divider()
                        Button("移到废纸篓（可撤销）") { trash(c) }
                    }
                }
            }
        }.listStyle(.inset)
    }

    func trash(_ c: SizeNode) {
        app.trash([c.url]) { ok in
            guard ok, let p = c.parent else { return }
            p.children.removeAll { $0 === c }
            var a: SizeNode? = p
            while let x = a { x.size -= c.size; x.files -= c.files; a = x.parent }
            rev += 1
        }
    }
}

struct SunburstView: View {
    let node: SizeNode, rev: Int
    let onSelect: (SizeNode) -> Void
    struct Seg { let node: SizeNode; let r0, r1: CGFloat; let a0, a1: Double; let color: Color }

    func layout(_ side: CGFloat) -> [Seg] {
        var segs: [Seg] = []
        guard node.size > 0 else { return segs }
        let r0 = side * 0.20, r1 = side * 0.35, r2 = side * 0.49
        var a = -Double.pi / 2
        for (i, c) in node.children.enumerated() {
            let span = Double(c.size) / Double(node.size) * 2 * .pi
            if span < 0.004 { a += span; continue }
            let col = colorFor(c, i)
            segs.append(Seg(node: c, r0: r0, r1: r1, a0: a, a1: a + span, color: col))
            if c.isDir && c.size > 0 && span > 0.03 {
                var b = a
                for g in c.children {
                    let s2 = Double(g.size) / Double(c.size) * span
                    if s2 > 0.004 { segs.append(Seg(node: g, r0: r1 + 2, r1: r2, a0: b, a1: b + s2, color: col.opacity(g.isDir ? 0.65 : 0.35))) }
                    b += s2
                }
            }
            a += span
        }
        return segs
    }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let ctr = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            let segs = layout(side)
            ZStack {
                Canvas { ctx, _ in
                    for s in segs {
                        var p = Path()
                        p.addArc(center: ctr, radius: s.r1, startAngle: .radians(s.a0), endAngle: .radians(s.a1), clockwise: false)
                        p.addArc(center: ctr, radius: s.r0, startAngle: .radians(s.a1), endAngle: .radians(s.a0), clockwise: true)
                        p.closeSubpath()
                        ctx.fill(p, with: .color(s.color))
                        ctx.stroke(p, with: .color(Color(nsColor: .windowBackgroundColor)), lineWidth: 1)
                    }
                }
                VStack(spacing: 2) {
                    Text(fmtBytes(node.size)).font(.system(size: 16, weight: .bold)).monospacedDigit()
                    Text(node.name).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(maxWidth: side * 0.36)
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture().onEnded { v in
                let dx = v.location.x - ctr.x, dy = v.location.y - ctr.y
                let r = sqrt(dx * dx + dy * dy)
                var ang = atan2(Double(dy), Double(dx)); if ang < -Double.pi / 2 { ang += 2 * .pi }
                if let s = segs.first(where: { r >= $0.r0 && r <= $0.r1 && ang >= $0.a0 && ang <= $0.a1 }) { onSelect(s.node) }
                else if r < side * 0.2, let p = node.parent { onSelect(p) }
            })
            .help("点击扇区进入文件夹，点击中心返回上一级")
        }
    }
}
