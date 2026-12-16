import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - v0.9.1 纯原生中文拼音全拼 / 首字母匹配（系统 CFStringTransform + NSCache 懒缓存，零外部词库、空闲 0% CPU）
enum PinyinMatcher {
    private final class Entry: NSObject {
        let full: String
        let initials: String
        init(full: String, initials: String) { self.full = full; self.initials = initials }
    }
    private static let cache: NSCache<NSString, Entry> = {
        let c = NSCache<NSString, Entry>()
        c.countLimit = 4000
        return c
    }()

    static func isASCIIQuery(_ q: String) -> Bool {
        guard !q.isEmpty else { return false }
        var hasLetter = false
        for s in q.unicodeScalars {
            if !s.isASCII { return false }
            if (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) { hasLetter = true }
        }
        return hasLetter
    }

    static func containsCJK(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) { return true }
        }
        return false
    }

    private static func keys(for text: String) -> Entry {
        let k = text as NSString
        if let hit = cache.object(forKey: k) { return hit }
        var full = ""
        var initials = ""
        full.reserveCapacity(text.count * 3)
        initials.reserveCapacity(text.count)
        let mutable = NSMutableString()
        for ch in text {
            let isHan = ch.unicodeScalars.first.map { ($0.value >= 0x4E00 && $0.value <= 0x9FFF) || ($0.value >= 0x3400 && $0.value <= 0x4DBF) } ?? false
            if isHan {
                mutable.setString(String(ch))
                CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
                CFStringTransform(mutable, nil, kCFStringTransformStripCombiningMarks, false)
                let py = (mutable as String).lowercased().trimmingCharacters(in: .whitespaces)
                if !py.isEmpty {
                    full.append(py)
                    if let f = py.first { initials.append(f) }
                }
            } else {
                let low = String(ch).lowercased()
                full.append(low)
                if ch.isLetter || ch.isNumber { initials.append(low) }
            }
        }
        let e = Entry(full: full, initials: initials)
        cache.setObject(e, forKey: k)
        return e
    }

    /// 匹配分数（供命令面板排序）：全拼/首字母匹配返回 460~740，不匹配返回 nil
    static func score(_ rawQ: String, _ target: String) -> Int? {
        let q = rawQ.trimmingCharacters(in: .whitespaces).lowercased()
        guard isASCIIQuery(q), containsCJK(target) else { return nil }
        let e = keys(for: target)
        if e.initials == q || e.full == q { return 740 }
        if e.initials.hasPrefix(q) { return 680 - min(target.count, 100) }
        if e.full.hasPrefix(q) { return 640 - min(target.count, 100) }
        if let r = e.initials.range(of: q) {
            return 520 - min(e.initials.distance(from: e.initials.startIndex, to: r.lowerBound), 100)
        }
        if let r = e.full.range(of: q) {
            return 460 - min(e.full.distance(from: e.full.startIndex, to: r.lowerBound), 100)
        }
        return nil
    }

    static func matches(_ rawQ: String, in target: String) -> Bool {
        if target.localizedCaseInsensitiveContains(rawQ) { return true }
        return score(rawQ, target) != nil
    }

    static func matchesPrefix(_ rawQ: String, in target: String) -> Bool {
        let q = rawQ.lowercased()
        if target.lowercased().hasPrefix(q) { return true }
        guard isASCIIQuery(q), containsCJK(target) else { return false }
        let e = keys(for: target)
        return e.initials.hasPrefix(q) || e.full.hasPrefix(q)
    }
}

// MARK: - v0.9.1 纯本地自然语言搜索条件解析（零模型延迟、纯离线）
struct NaturalSearchPlan: Equatable {
    let summary: String
    let criteria: [SearchCriterion]
    let residualText: String
    let highConfidence: Bool
}

func parseNaturalQuery(_ raw: String) -> NaturalSearchPlan? {
    var rest = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rest.isEmpty else { return nil }
    var criteria: [SearchCriterion] = []
    var labels: [String] = []
    var hasTimeOrSize = false

    func consumeRegex(_ pattern: String, _ handle: ([String]) -> Void) {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
        let ns = rest as NSString
        guard let m = re.firstMatch(in: rest, range: NSRange(location: 0, length: ns.length)) else { return }
        var groups: [String] = []
        for i in 0..<m.numberOfRanges {
            let r = m.range(at: i)
            groups.append(r.location != NSNotFound ? ns.substring(with: r) : "")
        }
        handle(groups)
        rest = ns.replacingCharacters(in: m.range, with: " ")
    }

    // 1. 大小条件（如 "> 100MB" / "大于 500M" / "小于 10KB" / "大文件"）
    consumeRegex("(大于|超过|>=|>)\\s*(\\d+(?:\\.\\d+)?)\\s*(gb|g|mb|m|kb|k)\\b") { g in
        if let val = Double(g[2]) {
            let uStr = g[3].lowercased()
            let (uName, mult): (String, Double) = uStr.hasPrefix("g") ? ("GB", 1073741824) : (uStr.hasPrefix("m") ? ("MB", 1048576) : ("KB", 1024))
            var c = SearchCriterion(); c.field = .size; c.op = "bigger"; c.number = val; c.unit = mult
            criteria.append(c); labels.append("大于 \(g[2])\(uName)"); hasTimeOrSize = true
        }
    }
    consumeRegex("(小于|低于|<=|<)\\s*(\\d+(?:\\.\\d+)?)\\s*(gb|g|mb|m|kb|k)\\b") { g in
        if let val = Double(g[2]) {
            let uStr = g[3].lowercased()
            let (uName, mult): (String, Double) = uStr.hasPrefix("g") ? ("GB", 1073741824) : (uStr.hasPrefix("m") ? ("MB", 1048576) : ("KB", 1024))
            var c = SearchCriterion(); c.field = .size; c.op = "smaller"; c.number = val; c.unit = mult
            criteria.append(c); labels.append("小于 \(g[2])\(uName)"); hasTimeOrSize = true
        }
    }
    consumeRegex("(大文件|超大文件)") { _ in
        var c = SearchCriterion(); c.field = .size; c.op = "bigger"; c.number = 100; c.unit = 1048576
        criteria.append(c); labels.append("大于 100MB"); hasTimeOrSize = true
    }

    // 2. 时间条件（如 "今天" / "昨天" / "上周" / "最近7天" / "本月"）
    consumeRegex("(?:最近|近|过去)\\s*(\\d+)\\s*(天|日|周|星期|个月|月)") { g in
        if let n = Double(g[1]), n > 0 {
            let unit = g[2]
            let days = unit.contains("月") ? n * 30 : (unit.contains("周") || unit.contains("星期") ? n * 7 : n)
            var c = SearchCriterion(); c.field = .modified; c.op = "within"; c.number = days
            criteria.append(c); labels.append("近 \(Int(n))\(unit)"); hasTimeOrSize = true
        }
    }
    let dateAliases: [(String, Double, String)] = [
        ("今天|今日|\\btoday\\b", 1, "今天"),
        ("昨天|昨日|\\byesterday\\b", 2, "近 2 天"),
        ("本周|这周|近一周|\\bthis week\\b", 7, "近 7 天"),
        ("上周|\\blast week\\b", 14, "近 14 天"),
        ("本月|这个月|近一月|\\bthis month\\b|\\blast month\\b", 30, "近 30 天"),
        ("今年|近一年|\\bthis year\\b", 365, "近 1 年")
    ]
    for (pat, days, title) in dateAliases where !criteria.contains(where: { $0.field == .modified }) {
        consumeRegex(pat) { _ in
            var c = SearchCriterion(); c.field = .modified; c.op = "within"; c.number = days
            criteria.append(c); labels.append(title); hasTimeOrSize = true
        }
    }

    // 3. 文件种类（如 "视频" / "照片" / "pdf" / "压缩包"）
    let kindAliases: [(String, String, String)] = [
        ("视频|影片|录像|\\bvideos?\\b|\\bmovies?\\b", "public.movie", "影片"),
        ("照片|图片|图像|\\bphotos?\\b|\\bimages?\\b", "public.image", "图像"),
        ("音频|音乐|录音|\\baudio\\b|\\bmusic\\b", "public.audio", "音乐"),
        ("\\bpdf\\b", "com.adobe.pdf", "PDF"),
        ("压缩包|归档|\\barchives?\\b", "public.archive", "压缩包"),
        ("电子表格|表格|\\bexcel\\b|\\bspreadsheets?\\b", "public.spreadsheet", "电子表格"),
        ("幻灯片|演示文稿|\\bppt\\b", "public.presentation", "演示文稿"),
        ("文稿|文档|文本|\\bdocuments?\\b", "public.text", "文本"),
        ("文件夹|\\bfolders?\\b", "public.folder", "文件夹")
    ]
    for (pat, uti, title) in kindAliases where !criteria.contains(where: { $0.field == .kind }) {
        consumeRegex(pat) { _ in
            var c = SearchCriterion(); c.field = .kind; c.op = "is"; c.kind = uti
            criteria.append(c); labels.append(title)
        }
    }

    guard !criteria.isEmpty else { return nil }
    // 清理残留助词（如「上周的照片」去掉「的」）
    let cleaned = rest
        .replacingOccurrences(of: "的", with: " ")
        .split(whereSeparator: { $0.isWhitespace })
        .joined(separator: " ")
    var summary = labels.joined(separator: " · ")
    if !cleaned.isEmpty { summary += " · 含「\(cleaned)」" }
    let high = criteria.count >= 2 || hasTimeOrSize
    return NaturalSearchPlan(summary: summary, criteria: criteria, residualText: cleaned, highConfidence: high)
}

// MARK: - 搜索条件（仿访达：范围栏下方的条件行，可叠加多条）
enum CritField: String, Codable, CaseIterable {
    case name, contents, kind, modified, created, size, tag
    var title: String {
        switch self {
        case .name: return "名称"; case .contents: return "内容"; case .kind: return "种类"
        case .modified: return "上次修改日期"; case .created: return "创建日期"
        case .size: return "大小"; case .tag: return "标签"
        }
    }
    /// (值, 标题) — 只有一个时界面直接显示文字，不给弹出菜单
    var ops: [(String, String)] {
        switch self {
        case .name: return [("contains", "包含"), ("is", "是"), ("begins", "开头是"), ("ends", "结尾是")]
        case .contents: return [("contains", "包含")]
        case .kind, .tag: return [("is", "是")]
        case .modified, .created: return [("within", "在过去"), ("before", "早于"), ("after", "晚于")]
        case .size: return [("bigger", "大于"), ("smaller", "小于")]
        }
    }
}

let kindPresets: [(String, String)] = [
    ("文件夹", "public.folder"), ("图像", "public.image"), ("影片", "public.movie"),
    ("音乐", "public.audio"), ("PDF", "com.adobe.pdf"), ("演示文稿", "public.presentation"),
    ("电子表格", "public.spreadsheet"), ("文本", "public.text"), ("App", "com.apple.application"),
    ("压缩包", "public.archive")]
let sizeUnits: [(String, Double)] = [("KB", 1024), ("MB", 1048576), ("GB", 1073741824)]

struct SearchCriterion: Codable, Equatable, Identifiable {
    var id = UUID()
    var field: CritField = .name
    var op = "contains"
    var text = ""
    var number: Double = 7
    var unit: Double = 1048576
    var date = Date()
    var kind = "public.image"
    /// 切换字段后把运算符和取值重置成该字段的默认值
    mutating func resetForField() {
        op = field.ops[0].0; text = ""
        number = field == .size ? 10 : 7; unit = 1048576; date = Date(); kind = "public.image"
    }
    /// 能交给 Spotlight 的条件都进谓词（结果上限 2000，截断前先过滤才对）；
    /// 「内容」只靠谓词，客户端不重复读文件。
    var spotlight: NSPredicate? {
        switch field {
        case .name:
            guard !text.isEmpty else { return nil }
            switch op {
            case "is": return NSPredicate(format: "kMDItemFSName ==[cd] %@", text)
            case "begins": return NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "\(text)*")
            case "ends": return NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "*\(text)")
            default: return NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "*\(text)*")
            }
        case .contents:
            return text.isEmpty ? nil : NSPredicate(format: "kMDItemTextContent CONTAINS[cd] %@", text)
        case .kind:
            return NSPredicate(format: "kMDItemContentTypeTree == %@", kind)
        case .modified, .created:
            let a = field == .modified ? "kMDItemFSContentChangeDate" : "kMDItemFSCreationDate"
            switch op {
            case "within": return NSPredicate(format: "\(a) > %@", Date(timeIntervalSinceNow: -number * 86400) as NSDate)
            case "before": return NSPredicate(format: "\(a) < %@", date as NSDate)
            default: return NSPredicate(format: "\(a) > %@", date as NSDate)
            }
        case .size:
            return NSPredicate(format: op == "bigger" ? "kMDItemFSSize > %lld" : "kMDItemFSSize < %lld", Int64(number * unit))
        case .tag:
            return text.isEmpty ? nil : NSPredicate(format: "kMDItemUserTags == %@", text)
        }
    }
}

/// 客户端逐条套用（当前文件夹平铺过滤 + Spotlight 结果再校一遍，与谓词一致）
func matchCriterion(_ it: FileItem, _ c: SearchCriterion, now: Date = Date()) -> Bool {
    switch c.field {
    case .name:
        switch c.op {
        case "is": return it.name.caseInsensitiveCompare(c.text) == .orderedSame
        case "begins": return it.name.range(of: c.text, options: [.caseInsensitive, .anchored]) != nil
        case "ends": return it.name.range(of: c.text, options: [.caseInsensitive, .anchored, .backwards]) != nil
        default: return it.name.localizedCaseInsensitiveContains(c.text)
        }
    case .contents: return true   // 已由 Spotlight 谓词承担
    case .kind:
        if it.isFolderLike { return c.kind == "public.folder" }
        guard let want = UTType(c.kind) else { return false }
        // UTI 按需推导：种类条件很少用，不值得让 FileItem 常驻一个字段（1000 项刷新实测慢约 9ms）
        let t = UTType(filenameExtension: it.url.pathExtension)
            ?? (try? it.url.resourceValues(forKeys: [.contentTypeKey]).contentType)
        return t?.conforms(to: want) ?? false
    case .modified, .created:
        guard let d = c.field == .modified ? it.modified : it.created else { return false }
        switch c.op {
        case "within": return d > now.addingTimeInterval(-c.number * 86400)
        case "before": return d < c.date
        default: return d > c.date
        }
    case .size:
        let b = Int64(c.number * c.unit)
        return c.op == "bigger" ? it.size > b : it.size < b
    case .tag:
        return it.tags.contains(c.text)
    }
}

// MARK: - 已存搜索（仿访达「存储」智能文件夹：保存在侧栏，点开重跑）
struct SavedSearch: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var text: String
    var scope: SearchScope
    var matchMode: SearchMatch
    var criteria: [SearchCriterion]
}

#if FB_TESTING
var promptTextOverride: String?
#endif

/// 简单的文字输入对话框（存储搜索、重命名已存搜索、保存布局、重命名置顶文件夹）
func promptText(title: String, message: String, initial: String = "") -> String? {
    #if FB_TESTING
    if let o = promptTextOverride { return o.trimmingCharacters(in: .whitespaces) }
    if TestEnv.active { return initial.trimmingCharacters(in: .whitespaces) }
    #endif
    let a = NSAlert()
    a.messageText = title; a.informativeText = message
    let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    f.stringValue = initial; f.placeholderString = initial
    a.accessoryView = f
    a.addButton(withTitle: "好"); a.addButton(withTitle: "取消")
    a.window.initialFirstResponder = f
    return a.runModal() == .alertFirstButtonReturn ? f.stringValue.trimmingCharacters(in: .whitespaces) : nil
}

// MARK: - 搜索建议（仿访达：输入时下拉「智能筛选 / 名称匹配 / 内容包含 / 最近的搜索」）
struct SuggItem: Identifiable {
    enum Kind { case smartFilter(NaturalSearchPlan), nameMatch, contentsMatch, recent }
    let id = UUID()
    let kind: Kind
    let title: String
    let query: String
}

final class SuggState: ObservableObject {
    @Published var items: [SuggItem] = []
    @Published var sel = 0
}

struct SuggestionsView: View {
    @ObservedObject var state: SuggState
    let pick: (SuggItem) -> Void
    var body: some View {
        let tokens = state.items.filter { if case .recent = $0.kind { return false }; return true }
        let recs = state.items.filter { if case .recent = $0.kind { return true }; return false }
        VStack(alignment: .leading, spacing: 0) {
            if !tokens.isEmpty { section("建议"); rows(tokens) }
            if !recs.isEmpty { section("最近的搜索"); rows(recs) }
        }
        .padding(.vertical, 5)
        .frame(minWidth: 184, maxWidth: 320)
        .background(.regularMaterial)
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
    }
    func section(_ t: String) -> some View {
        Text(t).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 3)
    }
    func rows(_ list: [SuggItem]) -> some View {
        ForEach(list) { item in
            let i = state.items.firstIndex(where: { $0.id == item.id }) ?? -1
            let sym: String = {
                switch item.kind {
                case .smartFilter: return "sparkles"
                case .recent: return "clock"
                default: return "magnifyingglass"
                }
            }()
            Button { pick(item) } label: {
                HStack(spacing: 7) {
                    Image(systemName: sym).font(.system(size: 11)).foregroundStyle(i == state.sel ? .white : .secondary)
                    Text(item.title).font(.system(size: 13)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12).padding(.vertical, 4)
                .contentShape(Rectangle())
                .background(i == state.sel ? Color.accentColor.opacity(0.85) : .clear)
                .foregroundStyle(i == state.sel ? .white : .primary)
                .cornerRadius(4).padding(.horizontal, 5)
            }.buttonStyle(.plain)
        }
    }
}

/// 访达式建议下拉：一个不抢焦点的浮窗，键盘事件仍进搜索框（方向键/回车/Esc 由本地监视器转给面板）
final class SearchSuggestions {
    static let shared = SearchSuggestions()
    let state = SuggState()
    private var panel: NSPanel?
    private var keyMon: Any?, mouseMon: Any?
    private var obs: [NSObjectProtocol] = []
    private weak var field: NSTextField?
    var onPick: ((SuggItem) -> Void)?
    var isVisible: Bool { panel?.isVisible ?? false }

    func show(anchor tf: NSTextField, text: String, recents: [String], pick: @escaping (SuggItem) -> Void) {
        var items: [SuggItem] = []
        if !text.isEmpty {
            let nl = parseNaturalQuery(text)
            if let plan = nl, plan.highConfidence {
                items.append(SuggItem(kind: .smartFilter(plan), title: "智能筛选：\(plan.summary)", query: text))
            }
            items.append(SuggItem(kind: .nameMatch, title: "名称匹配「\(text)」", query: text))
            items.append(SuggItem(kind: .contentsMatch, title: "内容包含「\(text)」", query: text))
            if let plan = nl, !plan.highConfidence {
                items.append(SuggItem(kind: .smartFilter(plan), title: "智能筛选：\(plan.summary)", query: text))
            }
        }
        items += recents.filter { $0 != text && (text.isEmpty || $0.localizedCaseInsensitiveContains(text)) }
            .prefix(5).map { SuggItem(kind: .recent, title: $0, query: $0) }
        guard !items.isEmpty, let win = tf.window else { hide(); return }
        field = tf; onPick = pick
        state.items = items
        if state.sel >= items.count || state.sel < 0 { state.sel = 0 }
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 100),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isFloatingPanel = true; p.level = .floating; p.hasShadow = true
            p.backgroundColor = .clear; p.isOpaque = false
            p.contentView = NSHostingView(rootView: SuggestionsView(state: state) { [weak self] in self?.accept($0) })
            panel = p
        }
        let host = panel!.contentView!
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let tfRect = win.convertToScreen(tf.convert(tf.bounds, to: nil))
        let w = max(size.width, min(tfRect.width + 26, 220))
        // 右侧与搜索框外框对齐（且不超出当前窗口右边界与屏幕右边界），避免浮窗往右穿出窗口
        let boxMaxX = min(tfRect.maxX + 10, win.frame.maxX - 10)
        let screenMaxX = (win.screen ?? NSScreen.main)?.visibleFrame.maxX ?? .greatestFiniteMagnitude
        var x = min(tfRect.minX - 18, min(boxMaxX - w, screenMaxX - w - 8))
        x = max(x, (win.screen ?? NSScreen.main)?.visibleFrame.minX ?? x)
        panel!.setFrame(NSRect(x: x, y: tfRect.minY - size.height - 6, width: w, height: size.height), display: true)
        if panel!.parent !== win { panel!.parent?.removeChildWindow(panel!); win.addChildWindow(panel!, ordered: .above) }
        if !panel!.isVisible { panel!.orderFront(nil) }
        installMonitors()
        observeField(tf)
    }

    func hide() {
        panel?.parent?.removeChildWindow(panel!); panel?.orderOut(nil)
        field = nil; onPick = nil; state.sel = 0
        if let m = keyMon { NSEvent.removeMonitor(m); keyMon = nil }
        if let m = mouseMon { NSEvent.removeMonitor(m); mouseMon = nil }
        obs.forEach { NotificationCenter.default.removeObserver($0) }; obs = []
    }

    private func accept(_ item: SuggItem) {
        let cb = onPick; hide(); cb?(item)
    }

    private func move(_ d: Int) {
        guard !state.items.isEmpty else { return }
        state.sel = (state.sel + d + state.items.count) % state.items.count
    }

    private func installMonitors() {
        guard keyMon == nil else { return }
        keyMon = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, self.isVisible, let f = self.field,
                  e.window === f.window, (f.window?.firstResponder as? NSTextView)?.delegate === f else { return e }
            switch e.keyCode {
            case 125: self.move(1); return nil
            case 126: self.move(-1); return nil
            case 36, 76: if self.state.sel < self.state.items.count { self.accept(self.state.items[self.state.sel]) }; return nil
            case 53: self.hide(); return nil
            default: return e
            }
        }
        mouseMon = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            if let self, self.isVisible, e.window !== self.panel { self.hide() }
            return e
        }
    }

    private func observeField(_ tf: NSTextField) {
        obs.forEach { NotificationCenter.default.removeObserver($0) }; obs = []
        let nc = NotificationCenter.default
        obs.append(nc.addObserver(forName: NSControl.textDidEndEditingNotification, object: tf, queue: .main) { [weak self] _ in self?.hide() })
        obs.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: tf.window, queue: .main) { [weak self] _ in self?.hide() })
    }
}

/// 工具栏搜索框对应的 NSTextField（焦点与建议面板定位用）
func searchField(in w: NSWindow) -> NSTextField? {
    func find(_ v: NSView) -> NSTextField? {
        if let t = v as? NSTextField, t.isEditable, t.window != nil, (t.placeholderString ?? t.placeholderAttributedString?.string) == "搜索" { return t }
        for s in v.subviews { if let f = find(s) { return f } }
        return nil
    }
    let roots = [w.contentView?.superview].compactMap { $0 } + (w.toolbar?.items.compactMap { $0.view } ?? [])
    return roots.lazy.compactMap(find).first
}
