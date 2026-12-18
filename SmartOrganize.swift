import SwiftUI
import AppKit

// MARK: - v1.2.0 预览式本地智能整理规则（下载 / 相机素材一键归档，全可撤销）
// 纯本地、零第三方依赖、先预览后执行；整批移动与新建目录封装为单步 UndoOp，
// 随时可用 ⌘Z / ⌥⌘Z 一键完整还原。

struct SmartOrganizeReq: Identifiable {
    let id = UUID()
    let root: URL
}

enum OrganizeRuleKind: String, CaseIterable, Identifiable {
    case downloadsCleanup = "downloads"
    case mediaCreator = "media"
    case byType = "type"
    case byYearMonth = "yearMonth"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .downloadsCleanup: return "下载目录整理"
        case .mediaCreator: return "相机与剪辑素材"
        case .byType: return "按文件类型"
        case .byYearMonth: return "按修改年月"
        }
    }
    var subtitle: String {
        switch self {
        case .downloadsCleanup: return "自动分拣安装包、压缩包、文稿、图片、音视频与代码"
        case .mediaCreator: return "区分照片、视频、代理文件(LRF/SRT)、音频与剪辑工程"
        case .byType: return "通用归类：图片、视频、音频、文稿、压缩包、安装包、代码、其他"
        case .byYearMonth: return "按文件最后修改时间归入 YYYY-MM 文件夹（如 2026-12）"
        }
    }
    var symbol: String {
        switch self {
        case .downloadsCleanup: return "arrow.down.circle"
        case .mediaCreator: return "film.stack"
        case .byType: return "square.grid.2x2"
        case .byYearMonth: return "calendar"
        }
    }
}

struct OrganizeOptions: Equatable {
    var rule: OrganizeRuleKind = .downloadsCleanup
    var includeHidden: Bool = false
    var minAgeDays: Int = 0   // 0 = 全部文件；> 0 仅整理早于 N 天前修改的文件
}

struct OrganizeAction: Identifiable, Equatable {
    var id: URL { source }
    let source: URL
    let fileName: String
    let category: String
    let targetDir: URL
    let targetURL: URL
    let size: Int64
    let modified: Date?
    var selected: Bool = true
    let renamedForConflict: Bool
}

struct OrganizeExecutionResult {
    let movedCount: Int
    let createdDirsCount: Int
    let undoOp: UndoOp?
    let errors: [String]
}

enum SmartOrganizeEngine {
    private static let imageExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif", "svg", "ico", "psd", "ai", "raw", "dng", "cr2", "cr3", "nef", "arw", "raf"]
    private static let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "mts", "m2ts", "ts", "prores", "braw"]
    private static let proxyExts: Set<String> = ["lrf", "thm", "srt", "ass", "vtt", "lrv"]
    private static let audioExts: Set<String> = ["mp3", "m4a", "wav", "flac", "aac", "ogg", "aiff", "wma", "opus"]
    private static let docExts: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key", "md", "txt", "rtf", "csv", "tsv", "epub"]
    private static let archiveExts: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar"]
    private static let installerExts: Set<String> = ["dmg", "pkg", "mpkg", "iso"]
    private static let codeExts: Set<String> = ["swift", "py", "js", "ts", "tsx", "jsx", "json", "yaml", "yml", "toml", "xml", "html", "css", "sh", "zsh", "c", "cpp", "h", "hpp", "go", "rs", "java", "kt", "rb", "sql", "sqlite", "sqlite3"]
    private static let projectExts: Set<String> = ["fcpxml", "prproj", "drp", "aep", "blend", "sketch", "fig"]

    private static let ymFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        return f
    }()

    /// 纯函数：按选定规则返回单个文件对应的目标分类文件夹名称
    static func categoryName(for url: URL, modified: Date?, rule: OrganizeRuleKind) -> String {
        let ext = url.pathExtension.lowercased()
        switch rule {
        case .byYearMonth:
            if let d = modified { return ymFormatter.string(from: d) }
            return "未知日期"
        case .mediaCreator:
            if imageExts.contains(ext) { return "照片" }
            if videoExts.contains(ext) { return "视频素材" }
            if proxyExts.contains(ext) { return "代理与字幕" }
            if audioExts.contains(ext) { return "音频" }
            if projectExts.contains(ext) { return "剪辑工程" }
            return "其他素材"
        case .downloadsCleanup:
            if installerExts.contains(ext) { return "安装包" }
            if archiveExts.contains(ext) { return "压缩包" }
            if docExts.contains(ext) { return "文稿与表格" }
            if imageExts.contains(ext) { return "图片与截图" }
            if videoExts.contains(ext) || audioExts.contains(ext) { return "音视频" }
            if codeExts.contains(ext) { return "代码与数据" }
            return "其他文件"
        case .byType:
            if imageExts.contains(ext) { return "图片" }
            if videoExts.contains(ext) { return "视频" }
            if audioExts.contains(ext) { return "音频" }
            if docExts.contains(ext) { return "文稿" }
            if archiveExts.contains(ext) { return "压缩包" }
            if installerExts.contains(ext) { return "安装包" }
            if codeExts.contains(ext) { return "代码与配置" }
            return "其他"
        }
    }

    /// 扫描当前目录顶层普通文件（跳过子文件夹与系统包，避免打乱已有项目目录），生成无冲突的预览计划
    static func plan(in root: URL, options: OrganizeOptions, now: Date = Date()) -> [OrganizeAction] {
        let fm = FileManager.default
        let dir = root.standardizedFileURL
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey]
        var enumOpts: FileManager.DirectoryEnumerationOptions = []
        if !options.includeHidden { enumOpts.insert(.skipsHiddenFiles) }
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: enumOpts) else {
            return []
        }

        let cutoffDate: Date? = options.minAgeDays > 0
            ? now.addingTimeInterval(-Double(options.minAgeDays) * 86400)
            : nil

        var plannedTargets = Set<String>()
        var actions: [OrganizeAction] = []

        let sorted = urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        for raw in sorted {
            let u = raw.standardizedFileURL
            let rv = try? u.resourceValues(forKeys: Set(keys))
            let isDir = rv?.isDirectory ?? false
            let isPkg = rv?.isPackage ?? false
            // 仅整理顶层文件（不移动普通文件夹；.app 等包不自动移动，除非是 .dmg/.pkg 等普通安装包）
            if isDir || isPkg { continue }
            guard rv?.isRegularFile == true else { continue }

            let mod = rv?.contentModificationDate
            if let cutoff = cutoffDate, let m = mod, m > cutoff { continue }

            let cat = categoryName(for: u, modified: mod, rule: options.rule)
            let targetDir = dir.appendingPathComponent(cat, isDirectory: true)
            let desired = targetDir.appendingPathComponent(u.lastPathComponent)
            let resolved = uniqueURL(in: targetDir, name: u.lastPathComponent, copy: false) { cand in
                fm.fileExists(atPath: cand.path) || plannedTargets.contains(cand.standardizedFileURL.path)
            }.standardizedFileURL
            plannedTargets.insert(resolved.path)

            actions.append(OrganizeAction(
                source: u,
                fileName: u.lastPathComponent,
                category: cat,
                targetDir: targetDir,
                targetURL: resolved,
                size: Int64(rv?.fileSize ?? 0),
                modified: mod,
                selected: true,
                renamedForConflict: resolved.lastPathComponent != desired.lastPathComponent
            ))
        }
        return actions
    }

    /// 执行已勾选的整理动作，并组装单步 UndoOp（撤销时先移回全部原文件，再将本次新建的空分类文件夹移入废纸篓）
    static func execute(_ actions: [OrganizeAction], progress: OpProgress? = nil) -> OrganizeExecutionResult {
        let chosen = actions.filter { $0.selected }
        guard !chosen.isEmpty else {
            return OrganizeExecutionResult(movedCount: 0, createdDirsCount: 0, undoOp: nil, errors: [])
        }
        let fm = FileManager.default
        progress?.markRunning()
        progress?.total = chosen.count

        var createdDirs: [URL] = []
        var createdDirPaths = Set<String>()
        var movedPairs: [(URL, URL)] = []
        var errors: [String] = []

        for act in chosen {
            if progress?.isCancelled == true { break }
            defer { progress?.step() }

            let dirPath = act.targetDir.standardizedFileURL.path
            if !fm.fileExists(atPath: dirPath) {
                do {
                    try fm.createDirectory(at: act.targetDir, withIntermediateDirectories: true)
                    if createdDirPaths.insert(dirPath).inserted {
                        createdDirs.append(act.targetDir.standardizedFileURL)
                    }
                } catch {
                    errors.append("创建「\(act.category)」失败：\(error.localizedDescription)")
                    continue
                }
            }

            let finalDst: URL
            if fm.fileExists(atPath: act.targetURL.path) {
                finalDst = uniqueURL(in: act.targetDir, name: act.fileName, copy: false).standardizedFileURL
            } else {
                finalDst = act.targetURL.standardizedFileURL
            }

            do {
                try fm.moveItem(at: act.source, to: finalDst)
                movedPairs.append((act.source, finalDst))
            } catch {
                errors.append("移动「\(act.fileName)」失败：\(error.localizedDescription)")
            }
        }

        var ops: [UndoOp] = []
        if !createdDirs.isEmpty { ops.append(.created(createdDirs)) }
        if !movedPairs.isEmpty { ops.append(.moved(movedPairs)) }
        let undoOp: UndoOp? = ops.isEmpty ? nil : (ops.count == 1 ? ops[0] : .group(ops))

        return OrganizeExecutionResult(
            movedCount: movedPairs.count,
            createdDirsCount: createdDirs.count,
            undoOp: undoOp,
            errors: errors
        )
    }
}

// MARK: - 预览式智能整理弹窗（⌥⌘O）

struct SmartOrganizeSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    let root: URL
    let showHidden: Bool

    @State private var rule: OrganizeRuleKind = .downloadsCleanup
    @State private var minAgeDays: Int = 0
    @State private var includeHidden: Bool = false
    @State private var actions: [OrganizeAction] = []
    @State private var running = false

    private var selectedCount: Int { actions.filter { $0.selected }.count }
    private var categoryCounts: [(String, Int)] {
        let grouped = Dictionary(grouping: actions.filter { $0.selected }, by: { $0.category })
        return grouped.map { ($0.key, $0.value.count) }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            rulePickerBar
            Divider()
            previewList
            Divider()
            footerBar
        }
        .frame(width: 760, height: 540)
        .onAppear {
            includeHidden = showHidden
            // 若在「下载」目录自动默认下载整理，否则按目录内容自动选用顺手规则
            let name = root.lastPathComponent.lowercased()
            if name == "downloads" || name == "下载" {
                rule = .downloadsCleanup
            } else {
                rule = .byType
            }
            recomputePlan()
        }
        .onChange(of: rule) { _ in recomputePlan() }
        .onChange(of: minAgeDays) { _ in recomputePlan() }
        .onChange(of: includeHidden) { _ in recomputePlan() }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(accentGrad)
            VStack(alignment: .leading, spacing: 2) {
                Text("智能整理当前文件夹").font(.system(size: 14, weight: .semibold))
                Text(root.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Text("仅整理顶层文件 · 整批支持 ⌘Z 一键撤销")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
            Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var rulePickerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(OrganizeRuleKind.allCases) { r in
                    let active = rule == r
                    Button { rule = r } label: {
                        HStack(spacing: 6) {
                            Image(systemName: r.symbol).font(.system(size: 12))
                            Text(r.title).font(.system(size: 12, weight: active ? .semibold : .regular))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 7).fill(active ? accentA.opacity(0.16) : Color.primary.opacity(0.05)))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(active ? accentA.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 1))
                        .foregroundStyle(active ? AnyShapeStyle(accentA) : AnyShapeStyle(.primary))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 12) {
                Text(rule.subtitle).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("时间范围", selection: $minAgeDays) {
                    Text("全部文件").tag(0)
                    Text("7 天前").tag(7)
                    Text("30 天前").tag(30)
                }
                .pickerStyle(.menu).controlSize(.small).frame(width: 145)
                Toggle("含隐藏文件", isOn: $includeHidden).controlSize(.small).font(.caption)
            }
            if !categoryCounts.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(categoryCounts, id: \.0) { cat, cnt in
                            Text("\(cat) · \(cnt)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(Capsule().fill(accentA.opacity(0.11)))
                                .foregroundStyle(accentA)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(Color.primary.opacity(0.02))
    }

    private var previewList: some View {
        Group {
            if actions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle").font(.system(size: 32)).foregroundStyle(.tertiary)
                    Text("当前文件夹没有需要整理的顶层文件").font(.callout).foregroundStyle(.secondary)
                    Text("已有子文件夹会被自动保留，不会被打乱").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach($actions) { $act in
                        HStack(spacing: 10) {
                            Toggle("", isOn: $act.selected).labelsHidden().toggleStyle(.checkbox)
                            Image(nsImage: NSWorkspace.shared.icon(forFile: act.source.path))
                                .resizable().frame(width: 16, height: 16)
                            Text(act.fileName)
                                .font(.system(size: 12.5))
                                .lineLimit(1).truncationMode(.middle)
                                .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(.tertiary)
                            HStack(spacing: 4) {
                                Image(systemName: "folder.fill").font(.system(size: 11)).foregroundStyle(accentA)
                                Text("\(act.category)/\(act.targetURL.lastPathComponent)")
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle)
                                if act.renamedForConflict {
                                    Text("避重").font(.system(size: 9))
                                        .padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(Capsule().fill(Color.orange.opacity(0.18)))
                                        .foregroundStyle(.orange)
                                }
                            }
                            .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
                            Text(fmtBytes(act.size))
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                .frame(width: 64, alignment: .trailing)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if !actions.isEmpty {
                Button("全选") { for i in actions.indices { actions[i].selected = true } }.controlSize(.small)
                Button("全不选") { for i in actions.indices { actions[i].selected = false } }.controlSize(.small)
            }
            Text("共预览 \(actions.count) 项，已勾选 \(selectedCount) 项")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(running ? "正在整理…" : "开始整理（\(selectedCount) 项）") {
                runOrganize()
            }
            .buttonStyle(.borderedProminent).tint(accentA)
            .disabled(selectedCount == 0 || running)
        }
        .padding(.horizontal, 16).frame(height: 44)
    }

    private func recomputePlan() {
        let opts = OrganizeOptions(rule: rule, includeHidden: includeHidden, minAgeDays: minAgeDays)
        actions = SmartOrganizeEngine.plan(in: root, options: opts)
    }

    private func runOrganize() {
        let chosen = actions.filter { $0.selected }
        guard !chosen.isEmpty else { return }
        running = true
        app.applySmartOrganize(chosen, in: root) {
            running = false
            dismiss()
        }
    }
}
