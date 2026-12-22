import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - v1.3.0 已保存的搜索结果快照（固定结果列表，持久化到 UserDefaults，支持侧边栏直达、搜索框内回顾与导出清单）
struct SavedSearchResult: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var query: String
    var scope: SearchScope
    var matchMode: SearchMatch
    var rootPath: String
    var savedAt: Date = Date()
    var paths: [String]

    var count: Int { paths.count }

    /// 仍在磁盘上存在的项目 URL
    func existingURLs() -> [URL] {
        let fm = FileManager.default
        return paths.compactMap { p in
            fm.fileExists(atPath: p) ? URL(fileURLWithPath: p).standardizedFileURL : nil
        }
    }

    /// 导出为可读的 Markdown 清单
    func exportMarkdown() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var lines: [String] = [
            "# 搜索结果：\(name)",
            "",
            "- 关键词：\(query.isEmpty ? "（无）" : query)",
            "- 范围：\(scope.title)（\(matchMode == .contents ? "文件内容" : "文件名")）",
            "- 目录：\(rootPath)",
            "- 保存时间：\(df.string(from: savedAt))",
            "- 共 \(paths.count) 项",
            ""
        ]
        for (i, p) in paths.enumerated() {
            let name = (p as NSString).lastPathComponent
            lines.append("\(i + 1). **\(name)** — `\(p)`")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - Raycast 风格居中搜索框状态模型
final class SearchModalModel: ObservableObject {
    @Published private(set) var visible = false
    @Published var query = ""
    /// 与 Raycast / 访达一致：默认搜「整台 Mac」
    @Published var scope: SearchScope = .mac
    @Published var matchMode: SearchMatch = .name
    @Published var activeCriteria: [SearchCriterion] = []
    @Published var activeCriteriaSummary: String?
    @Published private(set) var results: [FileItem] = []
    @Published private(set) var contentSnippets: [String: String] = [:] // path -> 命中行预览
    @Published var selected = 0
    @Published private(set) var searching = false
    @Published private(set) var viewingSaved: SavedSearchResult? = nil
    @Published var showSaveBar = false
    @Published var saveName = ""
    @Published var statusToast: String? = nil

    weak var app: AppState?
    private var token = CancelToken()
    private var searchGen = 0
    private var toastGen = 0
    private var savedBaseItems: [FileItem] = []
    private var mdQuery: NSMetadataQuery?
    private var mdObservers: [NSObjectProtocol] = []

    deinit {
        stopMDQuery()
    }

    private func stopMDQuery() {
        mdQuery?.stop()
        mdQuery = nil
        mdObservers.forEach { NotificationCenter.default.removeObserver($0) }
        mdObservers = []
    }

    var rootURL: URL {
        guard let app = app else { return FileManager.default.homeDirectoryForCurrentUser }
        let tab = app.activeTab
        return (tab.viewMode == .column && !tab.isGlobalSearch ? tab.columnChain.last : nil) ?? tab.path
    }

    var naturalPlan: NaturalSearchPlan? {
        guard viewingSaved == nil, activeCriteria.isEmpty else { return nil }
        return parseNaturalQuery(query)
    }

    func toggle() {
        visible ? close() : open()
    }

    func open(initialQuery: String? = nil, savedResult: SavedSearchResult? = nil) {
        guard let app = app else { return }
        if let w = app.testWindow ?? NSApplication.shared.keyWindow, w.attachedSheet != nil { NSSound.beep(); return }
        app.palette.close(refocus: false)
        token.cancel()
        stopMDQuery()
        searchGen += 1
        showSaveBar = false
        statusToast = nil
        activeCriteria = []
        activeCriteriaSummary = nil
        contentSnippets = [:]
        selected = 0
        searching = false

        if let sr = savedResult {
            viewingSaved = sr
            query = ""
            savedBaseItems = sr.existingURLs().map(makeItem)
            results = savedBaseItems
            visible = true
            return
        }

        viewingSaved = nil
        savedBaseItems = []
        if let q = initialQuery {
            query = q
        } else if !app.activeTab.searchText.isEmpty {
            query = app.activeTab.searchText
        } else {
            query = ""
        }
        visible = true
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            runSearch()
        } else {
            results = []
        }
    }

    func close(refocus: Bool = true) {
        token.cancel()
        stopMDQuery()
        searchGen += 1
        guard visible else { return }
        visible = false
        searching = false
        showSaveBar = false
        statusToast = nil
        viewingSaved = nil
        savedBaseItems = []
        results = []
        contentSnippets = [:]
        activeCriteria = []
        activeCriteriaSummary = nil
        if refocus { app?.focusActiveTable() }
    }

    func openSavedInsideModal(_ sr: SavedSearchResult) {
        token.cancel()
        stopMDQuery()
        searchGen += 1
        searching = false
        viewingSaved = sr
        query = ""
        showSaveBar = false
        activeCriteria = []
        activeCriteriaSummary = nil
        contentSnippets = [:]
        savedBaseItems = sr.existingURLs().map(makeItem)
        results = savedBaseItems
        selected = 0
    }

    func exitSavedView() {
        viewingSaved = nil
        savedBaseItems = []
        query = ""
        results = []
        selected = 0
    }

    func setQuery(_ q: String) {
        guard visible, q != query else { return }
        query = q
        if viewingSaved != nil {
            filterSavedItems()
            return
        }
        runSearch()
    }

    func setScope(_ s: SearchScope) {
        guard s != scope else { return }
        scope = s
        if viewingSaved == nil { runSearch() }
    }

    func setMatchMode(_ m: SearchMatch) {
        guard m != matchMode else { return }
        matchMode = m
        if viewingSaved == nil { runSearch() }
    }

    func applyNaturalPlan(_ plan: NaturalSearchPlan) {
        activeCriteria = plan.criteria
        activeCriteriaSummary = plan.summary
        query = plan.residualText
        runSearch()
    }

    func clearCriteria() {
        activeCriteria = []
        activeCriteriaSummary = nil
        runSearch()
    }

    private func filterSavedItems() {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            results = savedBaseItems
        } else {
            results = savedBaseItems.filter { PinyinMatcher.matches(q, in: $0.name) || $0.url.path.localizedCaseInsensitiveContains(q) }
        }
        selected = 0
    }

    /// 判断目录是否位于系统未建 Spotlight 索引的临时路径（如 /tmp、/var/folders）
    private static func isUnindexedTempPath(_ path: String) -> Bool {
        let p = resolvedFilePath(path)
        return p.hasPrefix("/private/tmp") || p.hasPrefix("/private/var")
    }

    /// 零磁盘 syscall：直接从 Spotlight 的 NSMetadataItem 内存属性构造 FileItem
    static func makeItemFromMetadata(_ md: NSMetadataItem) -> FileItem? {
        guard let p = md.value(forAttribute: NSMetadataItemPathKey) as? String, !p.isEmpty else { return nil }
        let url = URL(fileURLWithPath: p)
        let name = (md.value(forAttribute: NSMetadataItemFSNameKey) as? String) ?? url.lastPathComponent
        let types = (md.value(forAttribute: kMDItemContentTypeTree as String) as? [String]) ?? []
        let primaryType = md.value(forAttribute: kMDItemContentType as String) as? String
        let isDir = types.contains("public.folder") || primaryType == "public.folder"
        let isPkg = types.contains("com.apple.package") || types.contains("com.apple.bundle")
        let size = (md.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value ?? 0
        let mod = md.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date
        let cre = md.value(forAttribute: NSMetadataItemFSCreationDateKey) as? Date
        let hidden = (md.value(forAttribute: "kMDItemFSInvisible") as? NSNumber)?.boolValue ?? name.hasPrefix(".")
        let tags = (md.value(forAttribute: "kMDItemUserTags") as? [String]) ?? []
        let ut = primaryType.flatMap { UTType($0) } ?? UTType(filenameExtension: url.pathExtension)
        return FileItem(
            url: url,
            name: name,
            isDir: isDir,
            isPackage: isPkg,
            size: size,
            modified: mod,
            created: cre,
            kind: kindName(ut, isDir: isDir, isPackage: isPkg),
            hidden: hidden,
            tags: tags
        )
    }

    /// Raycast 风格相关性打分：精准/前缀匹配、用户常用目录、近期修改优先，系统缓存与依赖目录降权
    static func relevanceScore(item: FileItem, query: String, currentRootPath: String, homePath: String, now: Date) -> Int {
        var score = 0
        let q = query.lowercased()
        let name = item.name.lowercased()
        let stem = (name as NSString).deletingPathExtension
        if !q.isEmpty {
            if name == q || stem == q { score += 1200 }
            else if name.hasPrefix(q) { score += 800 }
            else if name.contains(q) { score += 350 }
            else if let py = PinyinMatcher.score(q, item.name) { score += py }
        }
        let path = item.url.path
        if !currentRootPath.isEmpty && (path == currentRootPath || path.hasPrefix(currentRootPath + "/")) {
            score += 280
        }
        let noiseTokens = [
            "/Library/Caches/", "/Library/Containers/", "/Library/Group Containers/",
            "/Library/Application Support/", "/System/", "/usr/", "/private/var/",
            "/node_modules/", "/.git/", "/.build/", "/DerivedData/"
        ]
        if noiseTokens.contains(where: { path.contains($0) }) {
            score -= 600
        } else if path.hasPrefix(homePath + "/Desktop/") ||
                  path.hasPrefix(homePath + "/Documents/") ||
                  path.hasPrefix(homePath + "/Downloads/") ||
                  path.hasPrefix("/Applications/") {
            score += 220
        } else if path.hasPrefix(homePath + "/") {
            score += 140
        } else if path.hasPrefix("/Volumes/") {
            score += 100
        }
        if let mod = item.modified {
            let age = now.timeIntervalSince(mod)
            if age < 7 * 86400 { score += 90 }
            else if age < 30 * 86400 { score += 45 }
            else if age < 365 * 86400 { score += 15 }
        }
        if item.isFolderLike { score += 20 }
        return score
    }

    /// 0ms 内存预匹配：立刻过滤当前目录（以及整台 Mac 模式下的收藏/置顶/最近目录）
    private func instantMemoryMatches(query q: String, crits: [SearchCriterion], scope: SearchScope, app: AppState, limit: Int) -> [FileItem] {
        var out: [FileItem] = []
        var seen = Set<String>()
        func consider(_ it: FileItem) {
            guard out.count < limit else { return }
            let p = it.url.standardizedFileURL.path
            guard seen.insert(p).inserted else { return }
            guard (q.isEmpty || PinyinMatcher.matches(q, in: it.name)) else { return }
            guard crits.allSatisfy({ $0.field == .contents || matchCriterion(it, $0) }) else { return }
            out.append(it)
        }
        for it in app.activeTab.items { consider(it) }
        if scope == .mac && crits.isEmpty && !q.isEmpty {
            let quickURLs = app.favorites + app.visiblePinnedFolders.map { $0.url } + app.recents.prefix(15)
            for u in quickURLs {
                let name = u.lastPathComponent
                if PinyinMatcher.matches(q, in: name) {
                    let std = u.standardizedFileURL
                    if seen.insert(std.path).inserted {
                        out.append(makeItem(std))
                    }
                }
            }
        }
        let now = Date()
        let rootPath = rootURL.standardizedFileURL.path
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        return out.sorted {
            Self.relevanceScore(item: $0, query: q, currentRootPath: rootPath, homePath: homePath, now: now) >
            Self.relevanceScore(item: $1, query: q, currentRootPath: rootPath, homePath: homePath, now: now)
        }
    }

    func runSearch() {
        token.cancel()
        stopMDQuery()
        let tok = CancelToken()
        token = tok
        searchGen += 1
        let gen = searchGen
        let q = query.trimmingCharacters(in: .whitespaces)
        let crits = activeCriteria

        guard !q.isEmpty || !crits.isEmpty else {
            searching = false
            results = []
            contentSnippets = [:]
            selected = 0
            return
        }

        guard let app = app else { return }
        let root = rootURL
        let hidden = app.showHidden
        let curScope = scope
        let curMode = matchMode
        let limit = 200

        // 1) 当前文件夹文件名搜索：直接过滤内存中的 items，零延迟
        if curMode == .name && curScope == .folder {
            let hits = instantMemoryMatches(query: q, crits: crits, scope: .folder, app: app, limit: limit)
            searching = false
            contentSnippets = [:]
            results = hits
            selected = 0
            return
        }

        // 2) 内容搜索（纯本地流式 ContentSearchEngine，零 Spotlight 依赖，支持取消）
        if curMode == .contents {
            guard !q.isEmpty else {
                searching = false; results = []; contentSnippets = [:]; selected = 0
                return
            }
            searching = true
            results = []
            contentSnippets = [:]
            selected = 0
            let searchRoot = curScope == .mac ? FileManager.default.homeDirectoryForCurrentUser : root
            let opts = ContentSearchOptions(caseSensitive: false, wholeWord: false, includeHidden: hidden, extensionsFilter: "")
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) { [weak self] in
                if tok.isCancelled { return }
                var collected: [FileItem] = []
                var snippets: [String: String] = [:]
                var seen = Set<String>()
                _ = ContentSearchEngine.search(root: searchRoot, query: q, options: opts, token: tok) { batch, _ in
                    if tok.isCancelled { return }
                    var newItems: [FileItem] = []
                    var newSnips: [String: String] = [:]
                    for h in batch {
                        if collected.count + newItems.count >= limit { break }
                        let p = h.url.standardizedFileURL.path
                        guard seen.insert(p).inserted else { continue }
                        let it = makeItem(h.url)
                        if crits.allSatisfy({ $0.field == .contents || matchCriterion(it, $0) }) {
                            newItems.append(it)
                            if let first = h.matches.first {
                                newSnips[p] = "L\(first.lineNumber): \(first.text)"
                            }
                        }
                    }
                    guard !newItems.isEmpty else { return }
                    collected.append(contentsOf: newItems)
                    for (k, v) in newSnips { snippets[k] = v }
                    let snapItems = Array(collected.prefix(limit))
                    let snapSnips = snippets
                    DispatchQueue.main.async {
                        guard let self = self, !tok.isCancelled, self.searchGen == gen else { return }
                        self.results = snapItems
                        self.contentSnippets = snapSnips
                        if self.selected >= self.results.count { self.selected = 0 }
                    }
                }
                DispatchQueue.main.async {
                    guard let self = self, !tok.isCancelled, self.searchGen == gen else { return }
                    self.searching = false
                }
            }
            return
        }

        // 3) 整台 Mac / 含子文件夹文件名搜索：
        //    先 0ms 填充内存即时命中，再经 50ms 轻防抖走 Spotlight 内存索引（毫秒级，零磁盘 syscall）+ 相关性排序；
        //    对未建 Spotlight 索引的临时目录（如 /tmp）或 Spotlight 0 命中（如中文拼音首字母/未索引外置盘）自动回退快速枚举。
        let instant = instantMemoryMatches(query: q, crits: crits, scope: curScope, app: app, limit: limit)
        searching = true
        contentSnippets = [:]
        results = instant
        selected = 0

        let rootPath = root.standardizedFileURL.path
        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let extVols = app.volumes.filter { $0.url.path != "/" }.map { $0.url }
        let useSpotlight: Bool = {
            if curScope == .mac { return true }
            return !Self.isUnindexedTempPath(rootPath)
        }()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self, !tok.isCancelled, self.searchGen == gen else { return }
            if useSpotlight {
                self.startSpotlightSearch(
                    query: q,
                    crits: crits,
                    scope: curScope,
                    root: root,
                    rootPath: rootPath,
                    homePath: homePath,
                    hidden: hidden,
                    limit: limit,
                    instant: instant,
                    extVols: extVols,
                    tok: tok,
                    gen: gen
                )
            } else {
                self.startFastFallbackSearch(
                    query: q,
                    crits: crits,
                    scope: curScope,
                    root: root,
                    rootPath: rootPath,
                    homePath: homePath,
                    hidden: hidden,
                    limit: limit,
                    instant: instant,
                    extVols: extVols,
                    tok: tok,
                    gen: gen
                )
            }
        }
    }

    /// 极速路径 1：macOS Spotlight 索引直查（NSMetadataQuery + 内存属性零 syscall + Raycast 相关性排序）
    private func startSpotlightSearch(
        query q: String,
        crits: [SearchCriterion],
        scope curScope: SearchScope,
        root: URL,
        rootPath: String,
        homePath: String,
        hidden: Bool,
        limit: Int,
        instant: [FileItem],
        extVols: [URL],
        tok: CancelToken,
        gen: Int
    ) {
        stopMDQuery()
        let mdq = NSMetadataQuery()
        var preds: [NSPredicate] = []
        if !q.isEmpty {
            let p1 = NSPredicate(format: "kMDItemFSName LIKE[cd] %@", "*\(q)*")
            let p2 = NSPredicate(format: "kMDItemDisplayName LIKE[cd] %@", "*\(q)*")
            preds.append(NSCompoundPredicate(orPredicateWithSubpredicates: [p1, p2]))
        }
        preds += crits.compactMap { $0.spotlight }
        mdq.predicate = preds.isEmpty ? NSPredicate(value: true)
            : (preds.count == 1 ? preds[0] : NSCompoundPredicate(andPredicateWithSubpredicates: preds))
        mdq.searchScopes = curScope == .mac ? [NSMetadataQueryLocalComputerScope] : [root]
        mdq.sortDescriptors = [NSSortDescriptor(key: kMDItemContentModificationDate as String, ascending: false)]
        mdq.notificationBatchingInterval = 0.08

        var lastPublish = Date.distantPast
        let collect: (Bool) -> Void = { [weak self] finished in
            guard let self = self, !tok.isCancelled, self.searchGen == gen, let activeQ = self.mdQuery, activeQ === mdq else { return }
            let now = Date()
            if !finished && now.timeIntervalSince(lastPublish) < 0.06 { return }
            lastPublish = now

            activeQ.disableUpdates()
            let total = activeQ.resultCount
            let scanCap = min(total, 600)
            var items: [FileItem] = []
            items.reserveCapacity(min(scanCap + instant.count, limit))
            var seen = Set<String>()

            // 保留内存即时命中（确保当前目录与拼音命中不丢失）
            for it in instant {
                let p = it.url.standardizedFileURL.path
                if seen.insert(p).inserted { items.append(it) }
            }

            for i in 0..<scanCap {
                guard let md = activeQ.result(at: i) as? NSMetadataItem,
                      let it = Self.makeItemFromMetadata(md) else { continue }
                if !hidden && it.hidden { continue }
                let p = it.url.standardizedFileURL.path
                guard seen.insert(p).inserted else { continue }
                if !crits.isEmpty && !crits.allSatisfy({ $0.field == .contents || matchCriterion(it, $0, now: now) }) { continue }
                items.append(it)
            }
            activeQ.enableUpdates()

            let ranked = items.sorted {
                Self.relevanceScore(item: $0, query: q, currentRootPath: rootPath, homePath: homePath, now: now) >
                Self.relevanceScore(item: $1, query: q, currentRootPath: rootPath, homePath: homePath, now: now)
            }
            self.results = Array(ranked.prefix(limit))
            if self.selected >= self.results.count { self.selected = 0 }

            if finished {
                self.stopMDQuery()
                // 若 Spotlight 0 命中（如中文拼音查询或未索引目录），自动回退快速本地扫描
                if self.results.isEmpty && (!q.isEmpty || !crits.isEmpty) {
                    self.startFastFallbackSearch(
                        query: q,
                        crits: crits,
                        scope: curScope,
                        root: root,
                        rootPath: rootPath,
                        homePath: homePath,
                        hidden: hidden,
                        limit: limit,
                        instant: instant,
                        extVols: extVols,
                        tok: tok,
                        gen: gen
                    )
                } else {
                    self.searching = false
                }
            }
        }

        let nc = NotificationCenter.default
        mdObservers.append(nc.addObserver(forName: .NSMetadataQueryGatheringProgress, object: mdq, queue: .main) { _ in collect(false) })
        mdObservers.append(nc.addObserver(forName: .NSMetadataQueryDidUpdate, object: mdq, queue: .main) { _ in collect(false) })
        mdObservers.append(nc.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: mdq, queue: .main) { _ in collect(true) })
        mdQuery = mdq
        if !mdq.start() {
            stopMDQuery()
            startFastFallbackSearch(
                query: q, crits: crits, scope: curScope, root: root,
                rootPath: rootPath, homePath: homePath, hidden: hidden,
                limit: limit, instant: instant, extVols: extVols, tok: tok, gen: gen
            )
        }
    }

    /// 极速路径 2：非索引目录 / 拼音兜底 / 外置盘回退（FastSearch.enumerate / catalogSearch + 40ms 批量节流）
    private func startFastFallbackSearch(
        query q: String,
        crits: [SearchCriterion],
        scope curScope: SearchScope,
        root: URL,
        rootPath: String,
        homePath: String,
        hidden: Bool,
        limit: Int,
        instant: [FileItem],
        extVols: [URL],
        tok: CancelToken,
        gen: Int
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if tok.isCancelled { return }
            var collected: [FileItem] = instant
            var seen = Set<String>(instant.map { $0.url.standardizedFileURL.path })
            let lock = NSLock()
            var lastPush = Date.distantPast

            func publish(force: Bool) {
                lock.lock()
                let now = Date()
                if !force && now.timeIntervalSince(lastPush) < 0.045 { lock.unlock(); return }
                lastPush = now
                let snap = collected
                lock.unlock()
                let ranked = snap.sorted {
                    Self.relevanceScore(item: $0, query: q, currentRootPath: rootPath, homePath: homePath, now: now) >
                    Self.relevanceScore(item: $1, query: q, currentRootPath: rootPath, homePath: homePath, now: now)
                }
                let finalSnap = Array(ranked.prefix(limit))
                DispatchQueue.main.async {
                    guard let self = self, !tok.isCancelled, self.searchGen == gen else { return }
                    self.results = finalSnap
                    if self.selected >= self.results.count { self.selected = 0 }
                }
            }

            func ingest(_ urls: [URL]) {
                guard !tok.isCancelled else { return }
                var addedCount = 0
                for u in urls {
                    if tok.isCancelled { break }
                    let std = u.standardizedFileURL
                    if !q.isEmpty && !PinyinMatcher.matches(q, in: std.lastPathComponent) { continue }
                    lock.lock()
                    let canAdd = collected.count < limit && !seen.contains(std.path)
                    lock.unlock()
                    guard canAdd else { continue }
                    let it = makeItem(std)
                    if !crits.allSatisfy({ $0.field == .contents || matchCriterion(it, $0) }) { continue }
                    lock.lock()
                    if collected.count < limit && seen.insert(std.path).inserted {
                        collected.append(it)
                        addedCount += 1
                    }
                    lock.unlock()
                }
                if addedCount > 0 { publish(force: false) }
            }

            if curScope == .mac && FastSearch.catalogSupported && !q.isEmpty && !PinyinMatcher.isASCIIQuery(q) {
                FastSearch.catalogSearch(
                    query: q,
                    showHidden: hidden,
                    limit: limit,
                    extraVolumes: extVols,
                    isCancelled: {
                        if tok.isCancelled { return true }
                        lock.lock(); let full = collected.count >= limit; lock.unlock()
                        return full
                    },
                    onBatch: { ingest($0) },
                    done: { _ in
                        publish(force: true)
                        DispatchQueue.main.async {
                            guard let self = self, !tok.isCancelled, self.searchGen == gen else { return }
                            self.searching = false
                        }
                    }
                )
            } else {
                let usePinyin = !q.isEmpty && PinyinMatcher.isASCIIQuery(q)
                let enumQuery = usePinyin ? "" : q
                FastSearch.enumerate(
                    root: curScope == .mac ? FileManager.default.homeDirectoryForCurrentUser : root,
                    query: enumQuery,
                    showHidden: hidden,
                    isCancelled: {
                        if tok.isCancelled { return true }
                        lock.lock(); let full = collected.count >= limit; lock.unlock()
                        return full
                    },
                    onBatch: { ingest($0) },
                    done: {
                        publish(force: true)
                        DispatchQueue.main.async {
                            guard let self = self, !tok.isCancelled, self.searchGen == gen else { return }
                            self.searching = false
                        }
                    }
                )
            }
        }
    }

    // MARK: 导航与动作
    func move(_ d: Int) {
        let count = currentSelectableCount
        guard count > 0 else { NSSound.beep(); return }
        selected = (selected + d + count) % count
    }

    var currentSelectableCount: Int {
        if viewingSaved != nil || !query.trimmingCharacters(in: .whitespaces).isEmpty || !activeCriteria.isEmpty {
            return results.count
        }
        return app?.savedSearchResults.count ?? 0
    }

    func activateSelected(command: Bool = false, option: Bool = false) {
        guard let app = app else { return }
        // 空查询首页：回车打开选中的已存结果
        if viewingSaved == nil && query.trimmingCharacters(in: .whitespaces).isEmpty && activeCriteria.isEmpty {
            let saved = app.savedSearchResults
            guard saved.indices.contains(selected) else { return }
            let sr = saved[selected]
            if command {
                close(refocus: false)
                app.openSavedSearchResult(sr)
            } else {
                openSavedInsideModal(sr)
            }
            return
        }

        guard results.indices.contains(selected) else { NSSound.beep(); return }
        let it = results[selected]
        if !query.trimmingCharacters(in: .whitespaces).isEmpty {
            app.recordSearch(query)
        }
        close(refocus: true)
        DispatchQueue.main.async {
            if option {
                let target = it.isFolderLike ? it.url : it.url.deletingLastPathComponent()
                app.openInOtherPane(target)
                if !it.isFolderLike { app.activeTab.selection = [it.url.standardizedFileURL] }
            } else if command {
                if it.isFolderLike { app.openInNewTab(it.url) }
                else { NSWorkspace.shared.open(it.url) }
            } else {
                app.go(it.url)
            }
        }
    }

    /// 触发内联「保存结果」命名条
    func beginSaveResults() {
        guard !results.isEmpty else {
            showToast("当前没有可保存的搜索结果")
            return
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            saveName = "\(q)（\(results.count) 项）"
        } else if let s = activeCriteriaSummary {
            saveName = "\(s)（\(results.count) 项）"
        } else {
            saveName = "搜索结果（\(results.count) 项）"
        }
        showSaveBar = true
    }

    /// 保存当前搜索结果快照（默认动作）
    @discardableResult
    func commitSaveSnapshot(customName: String? = nil) -> SavedSearchResult? {
        guard let app = app, !results.isEmpty else { return nil }
        let rawName = (customName ?? saveName).trimmingCharacters(in: .whitespaces)
        let finalName = rawName.isEmpty ? "搜索结果（\(results.count) 项）" : rawName
        let saved = app.saveSearchResult(
            name: finalName,
            query: query.trimmingCharacters(in: .whitespaces),
            scope: scope,
            matchMode: matchMode,
            rootPath: rootURL.path,
            urls: results.map { $0.url }
        )
        showSaveBar = false
        showToast("已保存结果「\(saved.name)」到侧边栏与搜索框")
        return saved
    }

    /// 存为动态已存搜索（侧边栏点击时重新执行查询）
    func saveAsDynamicSearch() {
        guard let app = app else { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty || !activeCriteria.isEmpty else { return }
        let rawName = saveName.trimmingCharacters(in: .whitespaces)
        let finalName = rawName.isEmpty ? (q.isEmpty ? (activeCriteriaSummary ?? "未命名搜索") : q) : rawName
        let s = SavedSearch(name: finalName, text: q, scope: scope, matchMode: matchMode, criteria: activeCriteria)
        app.savedSearches.removeAll { $0.name == s.name }
        app.savedSearches.append(s)
        Settings.savedSearches = app.savedSearches
        app.recordSearch(q)
        showSaveBar = false
        showToast("已存为动态搜索「\(finalName)」")
    }

    /// 导出当前结果清单到 Markdown 文件
    func exportCurrentResults() {
        guard let app = app, !results.isEmpty else { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        let snap = SavedSearchResult(
            name: saveName.trimmingCharacters(in: .whitespaces).isEmpty ? (q.isEmpty ? "搜索结果" : q) : saveName,
            query: q,
            scope: scope,
            matchMode: matchMode,
            rootPath: rootURL.path,
            paths: results.map { $0.url.standardizedFileURL.path }
        )
        showSaveBar = false
        app.exportSavedSearchResult(snap)
    }

    /// 把当前搜索结果直接展示到活动标签页列表里
    func openResultsInTab() {
        guard let app = app, !results.isEmpty else { return }
        let q = query.trimmingCharacters(in: .whitespaces)
        if let sr = viewingSaved {
            close(refocus: false)
            app.openSavedSearchResult(sr)
            return
        }
        let temp = SavedSearchResult(
            name: q.isEmpty ? (activeCriteriaSummary ?? "搜索结果") : "搜索：\(q)",
            query: q,
            scope: scope,
            matchMode: matchMode,
            rootPath: rootURL.path,
            paths: results.map { $0.url.standardizedFileURL.path }
        )
        if !q.isEmpty { app.recordSearch(q) }
        close(refocus: false)
        app.openSavedSearchResult(temp)
    }

    /// 把当前搜索结果批量加入文件架
    func addResultsToShelf() {
        guard let app = app, !results.isEmpty else { return }
        let urls = Array(results.prefix(200).map { $0.url })
        app.addToShelf(urls)
        showToast("已将 \(urls.count) 项加入文件架")
    }

    private func showToast(_ text: String) {
        toastGen += 1
        let g = toastGen
        statusToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
            guard let self = self, self.toastGen == g else { return }
            self.statusToast = nil
        }
    }
}

// MARK: - Raycast 风格上下左右居中浮层
struct SearchModalOverlay: View {
    @ObservedObject var m: SearchModalModel
    var body: some View {
        if m.visible {
            ZStack(alignment: .center) {
                Color.black.opacity(0.18)
                    .contentShape(Rectangle())
                    .onTapGesture { m.close() }
                SearchModalCard(m: m)
                    .padding(24)
            }
        }
    }
}

struct SearchModalCard: View {
    @EnvironmentObject var app: AppState
    @ObservedObject var m: SearchModalModel

    var body: some View {
        VStack(spacing: 0) {
            // 1. 顶部 Raycast 大输入框
            HStack(spacing: 10) {
                Image(systemName: m.viewingSaved != nil ? "bookmark.fill" : "magnifyingglass")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(m.viewingSaved != nil ? accentA : .secondary)

                SearchModalField(m: m).frame(height: 28)

                if m.searching {
                    ProgressView().controlSize(.small)
                }

                if !m.query.isEmpty {
                    Button {
                        m.setQuery("")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清空输入")
                }

                if m.viewingSaved == nil && !m.results.isEmpty {
                    Button {
                        m.beginSaveResults()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bookmark.fill").font(.system(size: 11))
                            Text("保存结果").font(.system(size: 12, weight: .medium))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(accentA.opacity(0.16)))
                        .overlay(Capsule().strokeBorder(accentA.opacity(0.4), lineWidth: 0.8))
                        .foregroundStyle(accentA)
                    }
                    .buttonStyle(.plain)
                    .help("保存当前搜索结果快照（⌘S）")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 56)

            Divider()

            // 2. 范围 / 模式筛选栏 或 已存结果横幅
            if let sr = m.viewingSaved {
                HStack(spacing: 8) {
                    Button { m.exitSavedView() } label: {
                        Label("返回", systemImage: "chevron.left").font(.system(size: 11.5))
                    }
                    .buttonStyle(.borderless)
                    Text("已存结果「\(sr.name)」· \(m.results.count) 项")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Button("在列表中打开") { m.openResultsInTab() }
                        .controlSize(.small)
                    Button("导出清单…") { app.exportSavedSearchResult(sr) }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(accentA.opacity(0.07))
                Divider()
            } else {
                HStack(spacing: 8) {
                    Picker("", selection: Binding(get: { m.scope }, set: { m.setScope($0) })) {
                        Text("整台 Mac").tag(SearchScope.mac)
                        Text("含子文件夹").tag(SearchScope.subfolders)
                        Text(cachedDisplayName(m.rootURL.path)).tag(SearchScope.folder)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)

                    Picker("", selection: Binding(get: { m.matchMode }, set: { m.setMatchMode($0) })) {
                        Text("文件名").tag(SearchMatch.name)
                        Text("内容").tag(SearchMatch.contents)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)

                    if let summary = m.activeCriteriaSummary {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles").font(.system(size: 10))
                            Text(summary).font(.system(size: 11)).lineLimit(1)
                            Button { m.clearCriteria() } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            }.buttonStyle(.plain)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(accentA.opacity(0.15)))
                        .foregroundStyle(accentA)
                    } else if let nl = m.naturalPlan {
                        Button {
                            m.applyNaturalPlan(nl)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "sparkles").font(.system(size: 10))
                                Text("智能筛选：\(nl.summary)").font(.system(size: 11)).lineLimit(1)
                            }
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                        .buttonStyle(.plain)
                        .help("点击应用自然语言筛选条件")
                    }

                    Spacer(minLength: 4)

                    if !m.results.isEmpty || m.searching {
                        Text(m.searching ? "已找到 \(m.results.count) 项…" : "共 \(m.results.count) 项")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(Color.primary.opacity(0.025))
                Divider()
            }

            // 3. 内联保存结果条（点「保存结果」或按 ⌘S 展开）
            if m.showSaveBar {
                HStack(spacing: 8) {
                    Image(systemName: "bookmark.circle.fill").foregroundStyle(accentA)
                    TextField("输入保存名称…", text: $m.saveName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .frame(maxWidth: 230)
                        .onSubmit { _ = m.commitSaveSnapshot() }
                    Button("保存快照") { _ = m.commitSaveSnapshot() }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(accentA)
                    Button("存为动态搜索") { m.saveAsDynamicSearch() }
                        .controlSize(.small)
                        .help("保存查询条件，下次点击自动重新搜索")
                    Button("导出…") { m.exportCurrentResults() }
                        .controlSize(.small)
                        .help("导出当前结果列表为 Markdown 清单")
                    Spacer(minLength: 0)
                    Button { m.showSaveBar = false } label: {
                        Image(systemName: "xmark").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .background(accentA.opacity(0.08))
                Divider()
            }

            // 4. 轻提示条
            if let toast = m.statusToast {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 12))
                    Text(toast).font(.system(size: 12))
                    Spacer()
                }
                .padding(.horizontal, 14)
                .frame(height: 28)
                .background(Color.green.opacity(0.10))
                Divider()
            }

            // 5. 主体内容区：空输入显示「已保存的搜索结果 + 最近搜索」；有输入/查看已存结果显示文件列表
            if m.viewingSaved == nil && m.query.trimmingCharacters(in: .whitespaces).isEmpty && m.activeCriteria.isEmpty {
                homeEmptyView
            } else if m.results.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: m.searching ? "magnifyingglass" : "doc.text.magnifyingglass")
                        .font(.system(size: 26))
                        .foregroundStyle(.tertiary)
                    Text(m.searching ? "正在搜索…" : "没有找到匹配的文件或文件夹")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 180)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(m.results.enumerated()), id: \.element.url) { i, it in
                                SearchResultRow(
                                    item: it,
                                    snippet: m.contentSnippets[it.url.standardizedFileURL.path],
                                    selected: i == m.selected
                                )
                                .id(it.url)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    m.selected = i
                                    m.activateSelected(
                                        command: NSEvent.modifierFlags.contains(.command),
                                        option: NSEvent.modifierFlags.contains(.option)
                                    )
                                }
                            }
                        }
                        .padding(6)
                    }
                    .frame(height: min(max(CGFloat(m.results.count) * 46 + 12, 160), 390))
                    .onChange(of: m.selected) { s in
                        if m.results.indices.contains(s) {
                            proxy.scrollTo(m.results[s].url)
                        }
                    }
                }
            }

            Divider()

            // 6. 底部 Raycast 快捷键与批处理栏
            HStack(spacing: 12) {
                Text("↑↓ 选择")
                Text("↩ 定位")
                Text("⌘↩ 打开")
                Text("⌥↩ 另一栏")
                Text("⌘S 保存结果")
                Text("Esc 关闭")
                Spacer()
                if !m.results.isEmpty {
                    Button {
                        m.addResultsToShelf()
                    } label: {
                        Label("存入文件架", systemImage: "tray.and.arrow.down")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("把当前搜索结果批量加入文件架")

                    Button {
                        m.openResultsInTab()
                    } label: {
                        Label("在列表中查看", systemImage: "list.bullet.rectangle")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.borderless)
                    .help("在主文件列表中查看全部搜索结果")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .frame(height: 32)
        }
        .frame(width: 680)
        .background(VisualEffectBG())
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 28, y: 12)
        .accessibilityIdentifier("search-modal")
    }

    private var homeEmptyView: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                if !app.savedSearchResults.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("已保存的搜索结果")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("回车查看 · ⌘↩ 在列表中打开")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 10)

                        ForEach(Array(app.savedSearchResults.enumerated()), id: \.element.id) { i, sr in
                            HStack(spacing: 10) {
                                Image(systemName: "bookmark.square.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(accentA)
                                    .frame(width: 22, height: 22)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(sr.name)
                                        .font(.system(size: 13, weight: .medium))
                                        .lineLimit(1)
                                    Text("\(sr.count) 项 · \(sr.scope.title) · \(fmtDate(sr.savedAt))")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Button {
                                    m.close(refocus: false)
                                    app.openSavedSearchResult(sr)
                                } label: {
                                    Image(systemName: "arrow.up.right.square")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("在主列表中打开")

                                Button {
                                    app.exportSavedSearchResult(sr)
                                } label: {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("导出为 Markdown 清单")

                                Button {
                                    app.removeSavedSearchResult(sr)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("删除此已存结果")
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 42)
                            .background(RoundedRectangle(cornerRadius: 8).fill(i == m.selected ? accentA.opacity(0.16) : Color.clear))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                m.selected = i
                                m.openSavedInsideModal(sr)
                            }
                        }
                    }
                }

                if !app.recentSearches.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("最近搜索")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清空") { app.clearRecentSearches() }
                                .buttonStyle(.plain)
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 10)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(app.recentSearches, id: \.self) { rec in
                                    Button {
                                        m.setQuery(rec)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(.secondary)
                                            Text(rec).font(.system(size: 12)).lineLimit(1)
                                        }
                                        .padding(.horizontal, 9).padding(.vertical, 4)
                                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 10)
                        }
                    }
                }

                if app.savedSearchResults.isEmpty && app.recentSearches.isEmpty {
                    VStack(spacing: 6) {
                        Text("输入文件名、拼音首字母或自然语言（如「上周的视频」「> 100MB」）")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        Text("找到结果后可按 ⌘S 一键保存结果快照，随时回到这里或侧边栏查阅")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 36)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 4)
        }
        .frame(maxHeight: 280)
    }
}

struct SearchResultRow: View {
    let item: FileItem
    let snippet: String?
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: ThumbCache.listIcon(item))
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let snip = snippet, !snip.isEmpty {
                    Text(snip)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(accentA)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(PaletteEngine.abbreviate(item.url.deletingLastPathComponent().path))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 10)

            VStack(alignment: .trailing, spacing: 2) {
                Text(item.isFolderLike ? "文件夹" : fmtBytes(item.size))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(fmtDate(item.modified))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? accentA.opacity(0.18) : Color.clear))
    }
}

// MARK: - AppKit 输入框（支持中文输入法、↑↓/回车/⌘↩/⌥↩/⌘S/Esc）
final class SearchModalTextField: NSTextField {
    weak var model: SearchModalModel?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        for d in [0.0, 0.05, 0.18] {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in
                guard let s = self, let w = s.window, s.currentEditor() == nil, s.model?.visible == true else { return }
                if s.model?.showSaveBar == true { return }
                _ = w.makeFirstResponder(s)
            }
        }
    }
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        let flags = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, e.charactersIgnoringModifiers?.lowercased() == "s", model?.visible == true {
            model?.beginSaveResults()
            return true
        }
        if flags.contains(.option) && (e.keyCode == 36 || e.keyCode == 76), model?.visible == true {
            model?.activateSelected(command: flags.contains(.command), option: true)
            return true
        }
        return super.performKeyEquivalent(with: e)
    }
}

struct SearchModalField: NSViewRepresentable {
    @ObservedObject var m: SearchModalModel
    func makeCoordinator() -> C { C(m) }
    func makeNSView(context: Context) -> SearchModalTextField {
        let tf = SearchModalTextField(string: m.query)
        tf.model = m
        tf.placeholderString = m.viewingSaved != nil ? "在已存结果中筛选…" : "搜索文件、文件夹或内容…"
        tf.isBordered = false; tf.drawsBackground = false; tf.focusRingType = .none
        tf.font = .systemFont(ofSize: 18)
        tf.delegate = context.coordinator
        tf.cell?.isScrollable = true; tf.cell?.wraps = false
        tf.setAccessibilityIdentifier("search-modal-field")
        return tf
    }
    func updateNSView(_ v: SearchModalTextField, context: Context) {
        let ph = m.viewingSaved != nil ? "在已存结果中筛选…" : "搜索文件、文件夹或内容…"
        if v.placeholderString != ph { v.placeholderString = ph }
        if v.stringValue != m.query {
            v.stringValue = m.query
            if let ed = v.currentEditor() as? NSTextView {
                ed.selectedRange = NSRange(location: (v.stringValue as NSString).length, length: 0)
            }
        }
    }
    final class C: NSObject, NSTextFieldDelegate {
        let m: SearchModalModel
        init(_ m: SearchModalModel) { self.m = m }
        func controlTextDidChange(_ n: Notification) {
            guard let tf = n.object as? NSTextField else { return }
            m.setQuery(tf.stringValue)
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            switch sel {
            case #selector(NSResponder.moveUp(_:)): m.move(-1); return true
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)): m.move(1); return true
            case #selector(NSResponder.insertBacktab(_:)): m.move(-1); return true
            case #selector(NSResponder.cancelOperation(_:)):
                if m.showSaveBar { m.showSaveBar = false }
                else if m.viewingSaved != nil { m.exitSavedView() }
                else { m.close() }
                return true
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                let flags = NSApp.currentEvent?.modifierFlags ?? []
                m.activateSelected(command: flags.contains(.command), option: flags.contains(.option))
                return true
            default:
                if NSStringFromSelector(sel) == "noop:", let e = NSApp.currentEvent, e.type == .keyDown {
                    if e.keyCode == 36 || e.keyCode == 76 {
                        m.activateSelected(command: e.modifierFlags.contains(.command), option: e.modifierFlags.contains(.option))
                        return true
                    }
                    if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers?.lowercased() == "s" {
                        m.beginSaveResults()
                        return true
                    }
                }
                return false
            }
        }
    }
}
