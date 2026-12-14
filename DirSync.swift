import SwiftUI
import AppKit
import Foundation

// MARK: - v0.9 双栏目录对比与可视化安全同步（⌥⌘D）
// 默认采用元数据快比（相对路径 NFC 归一化 + 大小 + 修改时间 2s 容差，兼容 ExFAT/FAT32 外置盘），支持可选 SHA-256 内容校验；
// 所有覆盖写入与清理多余文件一律将旧文件移入废纸篓并打包记入 undoStack，支持 ⌥⌘Z / ⌘Z 一步完整回滚。

struct DirSyncReq: Identifiable {
    let id = UUID()
    let left: URL
    let right: URL
}

enum SyncDirection: String, CaseIterable, Identifiable {
    case leftToRight = "左 → 右 增量"
    case bidirectional = "左 ⇄ 右 双向合并"
    case rightToLeft = "左 ← 右 增量"
    var id: String { rawValue }
}

enum DirDiffStatus: String, Equatable {
    case onlyLeft = "仅左栏"
    case onlyRight = "仅右栏"
    case leftNewer = "左栏较新"
    case rightNewer = "右栏较新"
    case different = "内容不同"
    case identical = "两侧一致"

    var isDiff: Bool { self != .identical }
    var symbol: String {
        switch self {
        case .onlyLeft: return "arrow.right.circle.fill"
        case .onlyRight: return "arrow.left.circle.fill"
        case .leftNewer: return "clock.badge.checkmark"
        case .rightNewer: return "clock.arrow.2.circlepath"
        case .different: return "exclamationmark.triangle.fill"
        case .identical: return "checkmark.circle"
        }
    }
    var tint: Color {
        switch self {
        case .onlyLeft: return .blue
        case .onlyRight: return .purple
        case .leftNewer: return .green
        case .rightNewer: return .teal
        case .different: return .orange
        case .identical: return .secondary
        }
    }
}

enum PlannedSyncOp: Equatable {
    case copyLeftToRight(overwrite: Bool)
    case copyRightToLeft(overwrite: Bool)
    case trashRight
    case trashLeft
    case none

    var label: String {
        switch self {
        case .copyLeftToRight(let ow): return ow ? "覆盖到右栏（旧版进废纸篓）" : "新增到右栏"
        case .copyRightToLeft(let ow): return ow ? "覆盖到左栏（旧版进废纸篓）" : "新增到左栏"
        case .trashRight: return "右栏移到废纸篓"
        case .trashLeft: return "左栏移到废纸篓"
        case .none: return "跳过"
        }
    }
    var shortBadge: String {
        switch self {
        case .copyLeftToRight(let ow): return ow ? "覆盖 →" : "新增 →"
        case .copyRightToLeft(let ow): return ow ? "← 覆盖" : "← 新增"
        case .trashRight: return "废纸篓(右)"
        case .trashLeft: return "废纸篓(左)"
        case .none: return "跳过"
        }
    }
}

struct DirDiffEntry: Identifiable, Equatable {
    let id: String          // NFC 归一化相对路径
    let relPath: String     // 用于展示与落盘的相对路径
    let status: DirDiffStatus
    let leftURL: URL?
    let rightURL: URL?
    let leftSize: Int64
    let rightSize: Int64
    let leftDate: Date?
    let rightDate: Date?
    var selected: Bool
}

struct SyncExecResult {
    var copied = 0
    var overwritten = 0
    var trashed = 0
    var bytesWritten: Int64 = 0
    var undoOp: UndoOp?
    var errs: [String] = []
}

enum DirDiffEngine {
    struct FileMeta {
        let url: URL
        let relDisplay: String
        let size: Int64
        let modified: Date?
    }

    static let ignoredNames: Set<String> = [".DS_Store", ".localized", "Thumbs.db", "desktop.ini"]

    static func scanFiles(root: URL, recursive: Bool, includeHidden: Bool, isCancelled: () -> Bool) -> [String: FileMeta] {
        let fm = FileManager.default
        let stdRoot = root.standardizedFileURL.realFileURL
        let rootPrefix = stdRoot.path.hasSuffix("/") ? stdRoot.path : stdRoot.path + "/"
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        var out: [String: FileMeta] = [:]

        if !recursive {
            var opts: FileManager.DirectoryEnumerationOptions = []
            if !includeHidden { opts.insert(.skipsHiddenFiles) }
            guard let list = try? fm.contentsOfDirectory(at: stdRoot, includingPropertiesForKeys: keys, options: opts) else { return out }
            for var u in list {
                if isCancelled() { return out }
                let name = u.lastPathComponent
                if ignoredNames.contains(name) { continue }
                let v = try? u.resourceValues(forKeys: keySet)
                u.removeAllCachedResourceValues()
                if v?.isSymbolicLink == true || v?.isDirectory == true { continue }
                let key = name.precomposedStringWithCanonicalMapping
                out[key] = FileMeta(url: u, relDisplay: name, size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate)
            }
            return out
        }

        var opts: FileManager.DirectoryEnumerationOptions = []
        if !includeHidden { opts.insert(.skipsHiddenFiles) }
        guard let e = fm.enumerator(at: stdRoot, includingPropertiesForKeys: keys, options: opts, errorHandler: { _, _ in true }) else { return out }
        while var u = e.nextObject() as? URL {
            if isCancelled() { return out }
            let name = u.lastPathComponent
            if ignoredNames.contains(name) { continue }
            let v = try? u.resourceValues(forKeys: keySet)
            u.removeAllCachedResourceValues()
            if v?.isSymbolicLink == true { continue }
            if v?.isDirectory == true { continue }
            let full = u.standardizedFileURL.realFileURL.path
            guard full.hasPrefix(rootPrefix) else { continue }
            let rel = String(full.dropFirst(rootPrefix.count))
            guard !rel.isEmpty else { continue }
            let key = rel.precomposedStringWithCanonicalMapping
            out[key] = FileMeta(url: u, relDisplay: rel, size: Int64(v?.fileSize ?? 0), modified: v?.contentModificationDate)
        }
        return out
    }

    static func plan(for status: DirDiffStatus, direction: SyncDirection, deleteExtraneous: Bool) -> (op: PlannedSyncOp, defaultSelected: Bool) {
        switch status {
        case .identical:
            return (.none, false)
        case .onlyLeft:
            switch direction {
            case .leftToRight, .bidirectional: return (.copyLeftToRight(overwrite: false), true)
            case .rightToLeft: return deleteExtraneous ? (.trashLeft, true) : (.none, false)
            }
        case .onlyRight:
            switch direction {
            case .rightToLeft, .bidirectional: return (.copyRightToLeft(overwrite: false), true)
            case .leftToRight: return deleteExtraneous ? (.trashRight, true) : (.none, false)
            }
        case .leftNewer:
            switch direction {
            case .leftToRight, .bidirectional: return (.copyLeftToRight(overwrite: true), true)
            case .rightToLeft: return (.copyRightToLeft(overwrite: true), false)   // 右栏较旧：默认不反向覆盖较新文件
            }
        case .rightNewer:
            switch direction {
            case .rightToLeft, .bidirectional: return (.copyRightToLeft(overwrite: true), true)
            case .leftToRight: return (.copyLeftToRight(overwrite: true), false)   // 右栏较新：默认保护较新文件，用户可手动勾选
            }
        case .different:
            switch direction {
            case .leftToRight: return (.copyLeftToRight(overwrite: true), true)
            case .rightToLeft: return (.copyRightToLeft(overwrite: true), true)
            case .bidirectional: return (.copyLeftToRight(overwrite: true), false) // 双向且同时间不同内容：交由用户勾选确认
            }
        }
    }

    static func compare(
        left: URL,
        right: URL,
        direction: SyncDirection = .leftToRight,
        recursive: Bool = true,
        includeHidden: Bool = false,
        verifyHash: Bool = false,
        deleteExtraneous: Bool = false,
        mtimeTolerance: TimeInterval = 2.0,
        isCancelled: () -> Bool = { false }
    ) -> [DirDiffEntry] {
        let lMap = scanFiles(root: left, recursive: recursive, includeHidden: includeHidden, isCancelled: isCancelled)
        if isCancelled() { return [] }
        let rMap = scanFiles(root: right, recursive: recursive, includeHidden: includeHidden, isCancelled: isCancelled)
        if isCancelled() { return [] }

        let allKeys = Set(lMap.keys).union(rMap.keys).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var out: [DirDiffEntry] = []
        out.reserveCapacity(allKeys.count)

        for k in allKeys {
            if isCancelled() { return [] }
            let lm = lMap[k], rm = rMap[k]
            let status: DirDiffStatus
            if let l = lm, rm == nil {
                status = .onlyLeft
                let p = plan(for: status, direction: direction, deleteExtraneous: deleteExtraneous)
                out.append(DirDiffEntry(id: k, relPath: l.relDisplay, status: status, leftURL: l.url, rightURL: nil,
                                        leftSize: l.size, rightSize: 0, leftDate: l.modified, rightDate: nil, selected: p.defaultSelected))
            } else if lm == nil, let r = rm {
                status = .onlyRight
                let p = plan(for: status, direction: direction, deleteExtraneous: deleteExtraneous)
                out.append(DirDiffEntry(id: k, relPath: r.relDisplay, status: status, leftURL: nil, rightURL: r.url,
                                        leftSize: 0, rightSize: r.size, leftDate: nil, rightDate: r.modified, selected: p.defaultSelected))
            } else if let l = lm, let r = rm {
                let dt = (l.modified?.timeIntervalSince1970 ?? 0) - (r.modified?.timeIntervalSince1970 ?? 0)
                if l.size != r.size {
                    if dt > mtimeTolerance { status = .leftNewer }
                    else if dt < -mtimeTolerance { status = .rightNewer }
                    else { status = .different }
                } else if verifyHash {
                    if l.size == 0 {
                        status = .identical
                    } else {
                        let sL = quickSampleHash(l.url, fileSize: l.size)
                        let sR = quickSampleHash(r.url, fileSize: r.size)
                        if sL != nil && sL == sR,
                           let fL = fullFileSHA256(l.url, isCancelled: isCancelled),
                           let fR = fullFileSHA256(r.url, isCancelled: isCancelled),
                           fL == fR {
                            status = .identical
                        } else if dt > mtimeTolerance {
                            status = .leftNewer
                        } else if dt < -mtimeTolerance {
                            status = .rightNewer
                        } else {
                            status = .different
                        }
                    }
                } else {
                    if dt > mtimeTolerance { status = .leftNewer }
                    else if dt < -mtimeTolerance { status = .rightNewer }
                    else { status = .identical }
                }
                let p = plan(for: status, direction: direction, deleteExtraneous: deleteExtraneous)
                out.append(DirDiffEntry(id: k, relPath: l.relDisplay, status: status, leftURL: l.url, rightURL: r.url,
                                        leftSize: l.size, rightSize: r.size, leftDate: l.modified, rightDate: r.modified, selected: p.defaultSelected))
            }
        }
        return out
    }

    /// 执行已勾选的同步项：新建目录与新拷入文件记入 .created，被覆盖旧文件与清理的多余文件移入废纸篓记入 .trashed，组合为单步 UndoOp。
    static func execute(
        entries: [DirDiffEntry],
        leftRoot: URL,
        rightRoot: URL,
        direction: SyncDirection,
        deleteExtraneous: Bool,
        progress: OpProgress? = nil
    ) -> SyncExecResult {
        let fm = FileManager.default
        let lBase = leftRoot.standardizedFileURL.realFileURL
        let rBase = rightRoot.standardizedFileURL.realFileURL
        var res = SyncExecResult()
        var createdPaths: [URL] = []
        var trashedPairs: [(URL, URL)] = []

        // 确保目标父目录存在，并记录本次首次新建的最顶层父目录（以便 ⌥⌘Z 一并移入废纸篓）
        func ensureParentDir(for dst: URL) throws {
            let parent = dst.deletingLastPathComponent().standardizedFileURL
            if fm.fileExists(atPath: parent.path) { return }
            var chain: [URL] = []
            var cur = parent
            while !fm.fileExists(atPath: cur.path) && cur.path != "/" && cur.path.count > 1 {
                chain.append(cur)
                let up = cur.deletingLastPathComponent().standardizedFileURL
                if up.path == cur.path { break }
                cur = up
            }
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            if let topNewDir = chain.last {
                createdPaths.append(topNewDir)
            }
        }

        func copySafe(from src: URL, to dst: URL, overwrite: Bool) throws {
            try ensureParentDir(for: dst)
            let srcTags = FileOps.readTags(src)
            let srcAttrs = try? fm.attributesOfItem(atPath: src.path)
            if fm.fileExists(atPath: dst.path) {
                guard overwrite else { return }
                let tmp = dst.deletingLastPathComponent().appendingPathComponent(".fb-sync-\(UUID().uuidString)")
                try fm.copyItem(at: src, to: tmp)
                var trashed: NSURL?
                do {
                    try fm.trashItem(at: dst, resultingItemURL: &trashed)
                } catch {
                    try? fm.removeItem(at: tmp)
                    throw error
                }
                do {
                    try fm.moveItem(at: tmp, to: dst)
                } catch {
                    if let t = trashed as URL? { try? fm.moveItem(at: t, to: dst) }
                    try? fm.removeItem(at: tmp)
                    throw error
                }
                if let t = trashed as URL? { trashedPairs.append((dst, t)) }
                if let m = srcAttrs?[.modificationDate] { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: dst.path) }
                if !srcTags.isEmpty { try? FileOps.setTags(dst, srcTags) }
                createdPaths.append(dst)
                res.overwritten += 1
            } else {
                try fm.copyItem(at: src, to: dst)
                if let m = srcAttrs?[.modificationDate] { try? fm.setAttributes([.modificationDate: m], ofItemAtPath: dst.path) }
                if !srcTags.isEmpty { try? FileOps.setTags(dst, srcTags) }
                createdPaths.append(dst)
                res.copied += 1
            }
        }

        progress?.markRunning()
        for e in entries where e.selected {
            if progress?.isCancelled == true { break }
            let op = plan(for: e.status, direction: direction, deleteExtraneous: deleteExtraneous).op
            if op == .none { continue }
            defer { progress?.step() }
            do {
                switch op {
                case .copyLeftToRight(let ow):
                    guard let src = e.leftURL else { continue }
                    let dst = rBase.appendingPathComponent(e.relPath)
                    try copySafe(from: src, to: dst, overwrite: ow)
                    res.bytesWritten += e.leftSize
                case .copyRightToLeft(let ow):
                    guard let src = e.rightURL else { continue }
                    let dst = lBase.appendingPathComponent(e.relPath)
                    try copySafe(from: src, to: dst, overwrite: ow)
                    res.bytesWritten += e.rightSize
                case .trashRight:
                    guard let target = e.rightURL, fm.fileExists(atPath: target.path) else { continue }
                    var trashed: NSURL?
                    try fm.trashItem(at: target, resultingItemURL: &trashed)
                    if let t = trashed as URL? { trashedPairs.append((target, t)) }
                    res.trashed += 1
                case .trashLeft:
                    guard let target = e.leftURL, fm.fileExists(atPath: target.path) else { continue }
                    var trashed: NSURL?
                    try fm.trashItem(at: target, resultingItemURL: &trashed)
                    if let t = trashed as URL? { trashedPairs.append((target, t)) }
                    res.trashed += 1
                case .none:
                    break
                }
            } catch {
                res.errs.append("「\(e.relPath)」：\(error.localizedDescription)")
            }
        }

        // 去重并折叠父子路径：新建了整个子文件夹时只记顶层新目录，撤销时整目录移入废纸篓不报错
        var seen = Set<String>()
        let uniqueCreated = withoutNested(createdPaths.filter { seen.insert($0.standardizedFileURL.path).inserted })
        var undoOps: [UndoOp] = []
        if !trashedPairs.isEmpty { undoOps.append(.trashed(trashedPairs)) }
        if !uniqueCreated.isEmpty { undoOps.append(.created(uniqueCreated)) }
        if undoOps.count == 1 { res.undoOp = undoOps[0] }
        else if !undoOps.isEmpty { res.undoOp = .group(undoOps) }
        return res
    }
}

// MARK: - 双栏目录对比与可视化同步弹窗
struct DirSyncSheet: View {
    enum Filter: String, CaseIterable {
        case allDiff = "全部差异"
        case onlyLeft = "仅左栏"
        case onlyRight = "仅右栏"
        case modified = "版本/内容差异"
        case identical = "相同项"
    }

    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss

    @State var leftDir: URL
    @State var rightDir: URL
    @State var direction: SyncDirection = .leftToRight
    @State var recursive = true
    @State var includeHidden = false
    @State var verifyHash = false
    @State var deleteExtraneous = false
    @State var filter: Filter = .allDiff
    @State var searchText = ""

    @State var entries: [DirDiffEntry] = []
    @State var comparing = false
    @State var syncing = false
    @State var summaryBanner: String?
    @State private var compareToken = CancelToken()

    init(req: DirSyncReq, showHidden: Bool) {
        _leftDir = State(initialValue: req.left)
        _rightDir = State(initialValue: req.right)
        _includeHidden = State(initialValue: showHidden)
    }

    var sameFolder: Bool {
        leftDir.standardizedFileURL.realFileURL.path == rightDir.standardizedFileURL.realFileURL.path
    }

    var filteredIndices: [Int] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        return entries.indices.filter { i in
            let e = entries[i]
            let passFilter: Bool = {
                switch filter {
                case .allDiff: return e.status.isDiff
                case .onlyLeft: return e.status == .onlyLeft
                case .onlyRight: return e.status == .onlyRight
                case .modified: return e.status == .leftNewer || e.status == .rightNewer || e.status == .different
                case .identical: return e.status == .identical
                }
            }()
            guard passFilter else { return false }
            if q.isEmpty { return true }
            return e.relPath.localizedCaseInsensitiveContains(q)
        }
    }

    var plannedStats: (count: Int, bytes: Int64, overwriteCount: Int, trashCount: Int) {
        var n = 0, b: Int64 = 0, ow = 0, tr = 0
        for e in entries where e.selected {
            let op = DirDiffEngine.plan(for: e.status, direction: direction, deleteExtraneous: deleteExtraneous).op
            switch op {
            case .copyLeftToRight(let o): n += 1; b += e.leftSize; if o { ow += 1 }
            case .copyRightToLeft(let o): n += 1; b += e.rightSize; if o { ow += 1 }
            case .trashLeft, .trashRight: n += 1; tr += 1
            case .none: break
            }
        }
        return (n, b, ow, tr)
    }

    var body: some View {
        let stats = plannedStats
        let diffCount = entries.filter { $0.status.isDiff }.count
        let sameCount = entries.count - diffCount

        VStack(spacing: 0) {
            // 顶部标题与目录选择栏
            HStack(spacing: 12) {
                Image(systemName: "arrow.left.arrow.right.square.fill").font(.title2).foregroundStyle(accentGrad)
                VStack(alignment: .leading, spacing: 2) {
                    Text("双栏目录对比与同步").font(.title3.bold())
                    Text("默认元数据毫秒级快比；覆盖旧文件与清理多余项一律移入废纸篓，支持 ⌥⌘Z 一键撤销").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("重新对比") { startCompare() }.disabled(comparing || syncing || sameFolder)
                Button("关闭") { compareToken.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)

            // 左右文件夹路径卡 + 交换按钮
            HStack(spacing: 10) {
                dirBox(title: "左栏目录", url: leftDir) { pickFolder(isLeft: true) }
                Button {
                    let tmp = leftDir; leftDir = rightDir; rightDir = tmp
                    startCompare()
                } label: {
                    Image(systemName: "arrow.left.arrow.right").font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                }
                .buttonStyle(.plain).help("交换左右对比目录")
                dirBox(title: "右栏目录", url: rightDir) { pickFolder(isLeft: false) }
            }
            .padding(.horizontal, 16).padding(.bottom, 10)

            // 同步策略与比较选项条
            HStack(spacing: 12) {
                Picker("方向", selection: $direction) {
                    ForEach(SyncDirection.allCases) { d in Text(d.rawValue).tag(d) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 310)
                .onChange(of: direction) { _ in reapplyDefaultSelection() }

                Toggle("包含子文件夹", isOn: $recursive).controlSize(.small)
                    .onChange(of: recursive) { _ in startCompare() }
                Toggle("隐藏文件", isOn: $includeHidden).controlSize(.small)
                    .onChange(of: includeHidden) { _ in startCompare() }
                Toggle("SHA-256 精确校验", isOn: $verifyHash).controlSize(.small)
                    .help("对同大小文件逐字节计算 SHA-256，适合严苛校验（大文件耗时较长）")
                    .onChange(of: verifyHash) { _ in startCompare() }

                if direction != .bidirectional {
                    Toggle(direction == .leftToRight ? "清理右栏多余项" : "清理左栏多余项", isOn: $deleteExtraneous)
                        .controlSize(.small)
                        .foregroundStyle(deleteExtraneous ? .orange : .primary)
                        .help("开启后将目标端多出的文件移入废纸篓（可撤销）；默认关闭只做安全增量")
                        .onChange(of: deleteExtraneous) { _ in reapplyDefaultSelection() }
                }
                Spacer()
            }
            .font(.system(size: 12))
            .padding(.horizontal, 16).padding(.bottom, 10)

            Divider()

            // 筛选条 + 搜索框
            HStack(spacing: 8) {
                Picker("", selection: $filter) {
                    Text("全部差异 (\(diffCount))").tag(Filter.allDiff)
                    Text("仅左栏 (\(entries.filter { $0.status == .onlyLeft }.count))").tag(Filter.onlyLeft)
                    Text("仅右栏 (\(entries.filter { $0.status == .onlyRight }.count))").tag(Filter.onlyRight)
                    Text("版本差异 (\(entries.filter { $0.status == .leftNewer || $0.status == .rightNewer || $0.status == .different }.count))").tag(Filter.modified)
                    Text("相同 (\(sameCount))").tag(Filter.identical)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)

                Spacer()
                if filter != .identical && !filteredIndices.isEmpty {
                    Button("全选当前") { setFilteredSelection(true) }.controlSize(.mini)
                    Button("全不选") { setFilteredSelection(false) }.controlSize(.mini)
                }
                TextField("过滤路径或文件名…", text: $searchText)
                    .textFieldStyle(.roundedBorder).controlSize(.small).frame(width: 175)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.primary.opacity(0.025))

            Divider()

            // 主体列表
            if sameFolder {
                VStack(spacing: 10) {
                    Image(systemName: "folder.badge.questionmark").font(.system(size: 36)).foregroundStyle(.orange)
                    Text("左右两栏当前指向同一个文件夹").font(.headline)
                    Text("请点击上方「选择…」更换其中一个目录，或在主窗口左右栏分别打开不同文件夹后再按 ⌥⌘D。").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if comparing {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.large)
                    Text(verifyHash ? "正在扫描目录并校验 SHA-256…" : "正在快速扫描对比两侧目录…").font(.subheadline).foregroundStyle(.secondary)
                    Button("取消") { compareToken.cancel(); comparing = false }.controlSize(.small)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredIndices.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: diffCount == 0 ? "checkmark.seal.fill" : "line.3.horizontal.decrease.circle")
                        .font(.system(size: 34)).foregroundStyle(diffCount == 0 ? .green : .secondary)
                    Text(diffCount == 0 ? "两侧目录内容完全一致（共 \(sameCount) 个文件）" : "当前筛选条件下没有项目")
                        .font(.subheadline).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 表头
                HStack(spacing: 8) {
                    Text("").frame(width: 20)
                    Text("相对路径").frame(maxWidth: .infinity, alignment: .leading)
                    Text("左栏大小 / 时间").frame(width: 155, alignment: .trailing)
                    Text("状态").frame(width: 84, alignment: .center)
                    Text("右栏大小 / 时间").frame(width: 155, alignment: .trailing)
                    Text("计划动作").frame(width: 112, alignment: .trailing)
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 16).frame(height: 24)
                .background(Color.primary.opacity(0.03))
                Divider()

                List {
                    ForEach(filteredIndices, id: \.self) { idx in
                        rowView(index: idx)
                    }
                }
                .listStyle(.inset)
            }

            Divider()

            // 底部执行与汇总栏
            HStack(spacing: 12) {
                if let msg = summaryBanner {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(msg).font(.system(size: 12, weight: .medium))
                } else {
                    Text("已勾选 \(stats.count) 项 · 预计写入 \(fmtBytes(stats.bytes))"
                         + (stats.overwriteCount > 0 ? " · 覆盖 \(stats.overwriteCount) 项（旧版进废纸篓）" : "")
                         + (stats.trashCount > 0 ? " · 移入废纸篓 \(stats.trashCount) 项" : ""))
                        .font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                if syncing {
                    ProgressView().controlSize(.small)
                    Text("正在同步…").font(.caption).foregroundStyle(.secondary)
                }
                Button("执行同步（\(stats.count) 项）") { runSync() }
                    .buttonStyle(.borderedProminent)
                    .tint(accentA)
                    .disabled(stats.count == 0 || comparing || syncing || sameFolder)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 940, height: 640)
        .onAppear { startCompare() }
        .onDisappear { compareToken.cancel() }
        .accessibilityIdentifier("dir-sync-sheet")
    }

    func dirBox(title: String, url: URL, pick: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: safeFolderIcon(url)).resizable().frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                Text(url.path).font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Button("选择…", action: pick).controlSize(.mini)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.8))
    }

    func rowView(index: Int) -> some View {
        let e = entries[index]
        let planned = DirDiffEngine.plan(for: e.status, direction: direction, deleteExtraneous: deleteExtraneous).op
        let actionable = planned != .none
        return HStack(spacing: 8) {
            if actionable {
                Toggle("", isOn: $entries[index].selected).labelsHidden().controlSize(.small).frame(width: 20)
            } else {
                Color.clear.frame(width: 20, height: 16)
            }
            Text(e.relPath)
                .font(.system(size: 12))
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(e.leftURL != nil ? "\(fmtBytes(e.leftSize)) · \(shortTime(e.leftDate))" : "—")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(e.leftURL != nil ? .primary : .tertiary)
                .frame(width: 155, alignment: .trailing)

            HStack(spacing: 3) {
                Image(systemName: e.status.symbol).font(.system(size: 10))
                Text(e.status.rawValue).font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(e.status.tint)
            .frame(width: 84, alignment: .center)

            Text(e.rightURL != nil ? "\(fmtBytes(e.rightSize)) · \(shortTime(e.rightDate))" : "—")
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(e.rightURL != nil ? .primary : .tertiary)
                .frame(width: 155, alignment: .trailing)

            Text(e.selected && actionable ? planned.shortBadge : "跳过")
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(e.selected && actionable ? accentA.opacity(0.14) : Color.primary.opacity(0.05)))
                .foregroundStyle(e.selected && actionable ? accentA : .secondary)
                .frame(width: 112, alignment: .trailing)
        }
        .padding(.vertical, 1)
        .contextMenu {
            if let lu = e.leftURL {
                Button("在左栏定位") { dismiss(); app.panes[0].tab.navigate(lu.deletingLastPathComponent()); app.panes[0].tab.selection = [lu] }
            }
            if let ru = e.rightURL {
                Button("在右栏定位") {
                    if !app.dual { app.dual = true }
                    dismiss()
                    app.panes[1].tab.navigate(ru.deletingLastPathComponent()); app.panes[1].tab.selection = [ru]
                }
            }
        }
    }

    func shortTime(_ d: Date?) -> String {
        guard let d = d else { return "" }
        return fmtDate(d)
    }

    func pickFolder(isLeft: Bool) {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.allowsMultipleSelection = false
        p.directoryURL = isLeft ? leftDir : rightDir
        p.prompt = "选择"
        if p.runModal() == .OK, let u = p.url {
            if isLeft { leftDir = u } else { rightDir = u }
            startCompare()
        }
    }

    func reapplyDefaultSelection() {
        summaryBanner = nil
        for i in entries.indices {
            let p = DirDiffEngine.plan(for: entries[i].status, direction: direction, deleteExtraneous: deleteExtraneous)
            entries[i].selected = p.defaultSelected
        }
    }

    func setFilteredSelection(_ on: Bool) {
        for i in filteredIndices {
            let op = DirDiffEngine.plan(for: entries[i].status, direction: direction, deleteExtraneous: deleteExtraneous).op
            if op != .none { entries[i].selected = on }
        }
    }

    func startCompare() {
        compareToken.cancel()
        summaryBanner = nil
        guard !sameFolder else { entries = []; comparing = false; return }
        let tok = CancelToken(); compareToken = tok
        comparing = true
        let l = leftDir, r = rightDir, dir = direction, rec = recursive, hid = includeHidden, vh = verifyHash, del = deleteExtraneous
        DispatchQueue.global(qos: .userInitiated).async {
            let list = DirDiffEngine.compare(left: l, right: r, direction: dir, recursive: rec, includeHidden: hid, verifyHash: vh, deleteExtraneous: del, isCancelled: { tok.isCancelled })
            DispatchQueue.main.async {
                guard !tok.isCancelled else { return }
                self.entries = list
                self.comparing = false
            }
        }
    }

    func runSync() {
        let snap = entries
        let count = plannedStats.count
        guard count > 0 else { return }
        syncing = true; summaryBanner = nil
        let l = leftDir, r = rightDir, dir = direction, del = deleteExtraneous
        let prog = app.beginOp("同步目录", count: count, kind: .copy, first: l.lastPathComponent, dest: r.lastPathComponent)
        app.opQueue.async {
            let res = DirDiffEngine.execute(entries: snap, leftRoot: l, rightRoot: r, direction: dir, deleteExtraneous: del, progress: prog)
            DispatchQueue.main.async {
                app.endOp(prog)
                syncing = false
                if let op = res.undoOp { app.recordUndo(op) }
                app.reload(dirs: [l, r, app.trashURL], includeBackground: true)
                if !res.errs.isEmpty {
                    app.showError("部分项目同步失败", res.errs.joined(separator: "\n"))
                }
                summaryBanner = "同步完成：新增 \(res.copied) 项、覆盖 \(res.overwritten) 项" + (res.trashed > 0 ? "、移入废纸篓 \(res.trashed) 项" : "") + "（可按 ⌥⌘Z 撤销）"
                startCompare()
            }
        }
    }
}
