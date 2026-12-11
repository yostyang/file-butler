import AppKit
import Foundation

// MARK: - 后台文件操作：进度、取消、同名冲突（访达行为）

/// 一次文件操作的进度，后台线程写、主线程读
final class OpProgress {
    private let lock = NSLock()
    private var _done = 0, _total = 0, _cancelled = false
    private var _bytesDone: Int64 = 0, _bytesTotal: Int64 = -1, _lastTick = Date()
    var verb = "拷贝"
    /// 进度窗口用：操作种类、项目名、目标文件夹、开始时间
    var kind: OpKind = .copy
    var firstName = "", destName = ""
    let started = Date()
    /// 本次操作还剩多少个同名冲突（决定冲突对话框是否显示「应用到全部」）
    var conflictsLeft: Int { get { lock.lock(); defer { lock.unlock() }; return _conflicts } set { lock.lock(); _conflicts = newValue; lock.unlock() } }
    private var _conflicts = 0
    var done: Int { lock.lock(); defer { lock.unlock() }; return _done }
    var total: Int { get { lock.lock(); defer { lock.unlock() }; return _total } set { lock.lock(); _total = newValue; lock.unlock() } }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
    /// 拷贝的字节数（-1 = 还在统计大小）
    var bytesTotal: Int64 { get { lock.lock(); defer { lock.unlock() }; return _bytesTotal } set { lock.lock(); _bytesTotal = newValue; lock.unlock() } }
    var bytesDone: Int64 { lock.lock(); defer { lock.unlock() }; return _bytesDone }
    /// 上一次有进展的时间（看门狗：长时间没有进展时在进度窗口里说明）
    var lastTick: Date { lock.lock(); defer { lock.unlock() }; return _lastTick }
    func addBytes(_ n: Int64) { guard n != 0 else { return }; lock.lock(); _bytesDone += n; _lastTick = Date(); lock.unlock() }
    func step() { lock.lock(); _done += 1; _lastTick = Date(); lock.unlock() }
    func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
    /// 排队中还是已经开始（后台队列是串行的）
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return _running }
    private var _running = false
    func markRunning() { lock.lock(); _running = true; _lastTick = Date(); lock.unlock() }
}
enum OpKind { case copy, move, trash, other }

/// 每个 copyfile 调用一份：记录这一项已经计入进度的字节数
final class CopyCtx {
    let p: OpProgress
    var counted: Int64 = 0      // 本项（含子文件）已计入的字节
    var cur: Int64 = 0          // 当前文件已计入的字节
    var err: Int32 = 0          // 回调收到错误时记录 errno（避免被后续清理覆盖或吞掉）
    init(_ p: OpProgress) { self.p = p }
}

enum Conflict { case replace, keepBoth, skip, stop }

struct TransferResult {
    var moved: [(URL, URL)] = []
    var copied: [URL] = []
    var replaced: [(URL, URL)] = []   // 被替换的旧项目 → 废纸篓中的位置（可撤销）
    var errs: [String] = []
    var cancelled = false
}

/// 拷贝回调：检查取消、统计已拷贝字节（copyfile 的 C 回调不能捕获变量，通过 ctx 传入）
private func copyCallback(_ what: Int32, _ stage: Int32, _ state: copyfile_state_t?, _ src: UnsafePointer<CChar>?, _ dst: UnsafePointer<CChar>?, _ ctx: UnsafeMutableRawPointer?) -> Int32 {
    guard let ctx = ctx else { return COPYFILE_CONTINUE }
    let c = Unmanaged<CopyCtx>.fromOpaque(ctx).takeUnretainedValue()
    if stage == COPYFILE_ERR || what == COPYFILE_RECURSE_ERROR {
        // 递归拷贝遇到错误（如无读权限）时必须返回 COPYFILE_QUIT，否则 copyfile 会吞掉错误并返回 0
        if c.err == 0 { c.err = errno != 0 ? errno : EIO }
        return COPYFILE_QUIT
    }
    if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS, let st = state {
        var copied: off_t = 0
        if copyfile_state_get(st, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
            let d = Int64(copied) - c.cur; if d > 0 { c.cur = Int64(copied); c.counted += d; c.p.addBytes(d) }
        }
        #if FB_TESTING
        if FileOps.testThrottleMs > 0 { usleep(UInt32(FileOps.testThrottleMs * 1000)) }
        #endif
    } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH, let s = src {
        // 克隆 / 小文件不会有数据进度回调：文件完成时补齐它的大小
        var st = stat(); if lstat(s, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG { let d = Int64(st.st_size) - c.cur; if d > 0 { c.counted += d; c.p.addBytes(d) } }
        c.cur = 0
    } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START { c.cur = 0 }
    return c.p.isCancelled ? COPYFILE_QUIT : COPYFILE_CONTINUE
}

extension FileOps {
    /// APFS 上用 clonefile（瞬间完成、不占额外空间），其他卷自动退回普通拷贝；可取消
    #if FB_TESTING
    /// 测试用：关闭克隆 / 每个数据块后暂停，让大文件拷贝可以被观察和取消
    static var noClone = false
    static var testThrottleMs = 0
    #endif
    static func copyItem(_ src: URL, to dst: URL, progress: OpProgress?, size: Int64 = 0) throws {
        let st = copyfile_state_alloc(); defer { copyfile_state_free(st) }
        let cb: copyfile_callback_t = copyCallback
        let c = CopyCtx(progress ?? OpProgress())
        let ctx = Unmanaged.passUnretained(c).toOpaque()
        copyfile_state_set(st, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(cb, to: UnsafeRawPointer.self))
        copyfile_state_set(st, UInt32(COPYFILE_STATE_STATUS_CTX), ctx)
        var f = COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW_SRC
        #if FB_TESTING
        if !noClone { f |= COPYFILE_CLONE }
        #else
        f |= COPYFILE_CLONE
        #endif
        let r = withExtendedLifetime(c) { copyfile(src.path, dst.path, st, copyfile_flags_t(f)) }
        if r != 0 || c.err != 0 {
            let e = c.err != 0 ? c.err : errno
            c.p.addBytes(-c.counted)             // 没拷完的这一项不算进度
            try? fm.removeItem(at: dst)          // 不留半截文件（访达也是这样）
            if c.p.isCancelled { throw FBError("已取消") }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(e))])
        }
        if size > c.counted { c.p.addBytes(size - c.counted) }
    }
    /// 一项（文件或文件夹）的总字节数，只用 lstat，不跟随符号链接
    static func treeSize(_ u: URL, cancelled: () -> Bool = { false }) -> Int64 {
        var st = stat(); guard lstat(u.path, &st) == 0 else { return 0 }
        if (st.st_mode & S_IFMT) != S_IFDIR { return Int64(st.st_size) }
        var sum: Int64 = 0, n = 0
        guard let e = fm.enumerator(at: u, includingPropertiesForKeys: [.totalFileSizeKey, .isRegularFileKey], options: []) else { return 0 }
        for case let f as URL in e {
            n += 1; if n % 2000 == 0 && cancelled() { break }
            if let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .totalFileSizeKey]), v.isRegularFile == true { sum += Int64(v.totalFileSize ?? 0) }
        }
        return sum
    }

    /// 访达规则：同一卷默认移动，跨卷默认拷贝；拷贝到原文件夹 = 「副本」；目标已有同名项目时询问（替换 / 保留两者 / 停止）
    /// 分两步：先按顺序逐项规划目标位置（冲突询问、替换都在这一步，和访达一样按顺序问），
    /// 再执行：同卷移动直接 rename(2)；拷贝用 clonefile/copyfile 4 路并行。
    static func transfer(_ urls: [URL], to rawDir: URL, mode: TransferMode, progress: OpProgress? = nil,
                         resolve: ((String, Bool) -> (Conflict, Bool))? = nil) -> TransferResult {
        let dir = rawDir.standardizedFileURL
        var res = TransferResult()
        var sticky: Conflict?
        var volCache: [String: Bool] = [:]
        var reserved = Set<String>()          // 本批次已占用的目标名（避免两项落到同一个名字）
        func taken(_ u: URL) -> Bool { reserved.contains(u.path) || lexists(u.path) }
        func unique(_ name: String, copy: Bool) -> URL { uniqueURL(in: dir, name: name, copy: copy, taken: taken) }
        progress?.markRunning()
        progress?.total = urls.count
        // 先数一遍会冲突的项目（只用 lstat，很快）
        if resolve != nil {
            var n = 0
            for raw in urls where raw.deletingLastPathComponent().standardizedFileURL.path != dir.path && lexists(dir.appendingPathComponent(raw.lastPathComponent).path) { n += 1 }
            progress?.conflictsLeft = n
        }
        var plan: [(src: URL, dst: URL, move: Bool, replace: Bool)] = []
        plan.reserveCapacity(urls.count)
        loop: for raw in urls {
            if progress?.isCancelled == true { res.cancelled = true; break }
            var replace = false
            let src = raw.standardizedFileURL, name = src.lastPathComponent
            let parent = src.deletingLastPathComponent().path
            if dir.path == src.path || dir.path.hasPrefix(src.path + "/") { res.errs.append("不能把「\(name)」放进它自身或它的子文件夹。"); progress?.step(); continue }
            var move = mode == .move
            if mode == .auto {
                if let v = volCache[parent] { move = v } else { move = sameVolume(src, dir); volCache[parent] = move }
            }
            let sameDir = parent == dir.path
            if move && sameDir { progress?.step(); continue }
            var dst = dir.appendingPathComponent(name)
            if !move && sameDir { dst = unique(name, copy: true) }
            else if taken(dst) {
                let c: Conflict
                if let s = sticky { c = s }
                else if let r = resolve { let (cc, all) = r(name, move); c = cc; if all { sticky = cc } }
                else { c = .keepBoth }
                if let p = progress { p.conflictsLeft = max(0, p.conflictsLeft - 1) }
                switch c {
                case .stop: res.cancelled = true; break loop
                case .skip: progress?.step(); continue
                case .keepBoth: dst = unique(name, copy: false)
                case .replace:
                    // 规划阶段只做标记，不动已有项目：新项目在执行阶段完整就位后才替换（见 commitReplace）。
                    // 这样后面的冲突点「停止」、取消或拷贝失败时，旧项目都原样留在原处。
                    if reserved.contains(dst.path) { dst = unique(name, copy: false) }   // 和本批次另一项同名：保留两者
                    else { replace = true }
                }
            }
            reserved.insert(dst.path)
            plan.append((src, dst, move, replace))
        }
        // 执行：移动（同卷 rename，失败或跨卷时交给 FileManager）
        let moves = plan.filter { $0.move }, copies = plan.filter { !$0.move }
        for m in moves {
            if progress?.isCancelled == true { res.cancelled = true; break }
            defer { progress?.step() }
            let name = m.src.lastPathComponent
            // 替换时先放到目标文件夹里的临时名下，旧项目在 commitReplace 之前一直不动
            let target = m.replace ? replaceTempURL(in: dir) : m.dst
            if renamex_np(m.src.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                if m.replace {
                    do { if let t = try commitReplace(tmp: target, dst: m.dst) { res.replaced.append((m.dst, t)) } }
                    catch {
                        _ = renamex_np(target.path, m.src.path, UInt32(RENAME_EXCL))   // 放回原处
                        res.errs.append("「\(name)」：无法替换已有项目（\(error.localizedDescription)）"); continue
                    }
                }
                res.moved.append((m.src, m.dst)); continue
            }
            let renameErr = errno
            if renameErr == EXDEV {
                // 跨卷移动 = 拷贝（有字节进度、可取消、不留半截）+ 删除原件
                let size = treeSize(m.src)
                if let p = progress { p.bytesTotal = max(0, p.bytesTotal) + size }
                do { try copyItem(m.src, to: target, progress: progress, size: size) }
                catch { if progress?.isCancelled != true { res.errs.append("「\(name)」：\(error.localizedDescription)") }; continue }
                if m.replace {
                    do { if let t = try commitReplace(tmp: target, dst: m.dst) { res.replaced.append((m.dst, t)) } }
                    catch { try? fm.removeItem(at: target); res.errs.append("「\(name)」：无法替换已有项目（\(error.localizedDescription)）"); continue }
                }
                do { try fm.removeItem(at: m.src); res.moved.append((m.src, m.dst)) }
                catch {
                    // 目标已经完整拷好，只是原件没删干净：按「已拷贝」记录（撤销时会把拷贝移到废纸篓），并明确告诉用户
                    res.copied.append(m.dst)
                    res.errs.append("「\(name)」：已拷贝到目标位置，但无法删除原件，原件可能只删除了一部分（\(error.localizedDescription)）")
                }
                continue
            }
            if m.replace {
                // 同卷 rename 失败但不是跨卷（少见）：不替换，报告错误，旧项目保持不动
                res.errs.append("「\(name)」：\(String(cString: strerror(renameErr)))"); continue
            }
            do { try fm.moveItem(at: m.src, to: m.dst); res.moved.append((m.src, m.dst)) }
            catch { res.errs.append("「\(name)」：\(error.localizedDescription)") }
        }
        // 执行：拷贝（4 路并行；结果按原顺序汇总）
        if !copies.isEmpty && !res.cancelled {
            // 先统计要拷贝的总字节数（进度窗口显示「已拷贝 x，共 y — 约剩 z」）
            let sizes = copies.map { treeSize($0.src, cancelled: { progress?.isCancelled == true }) }
            progress?.bytesTotal = sizes.reduce(0, +)
            var out = [String?](repeating: nil, count: copies.count)   // nil = 成功，否则为错误信息
            var ran = [Bool](repeating: false, count: copies.count)
            var trashedOld = [URL?](repeating: nil, count: copies.count)   // 替换时旧项目在废纸篓中的位置
            let lock = NSLock(); var next = 0
            let workers = min(4, copies.count)
            out.withUnsafeMutableBufferPointer { ob in ran.withUnsafeMutableBufferPointer { rb in trashedOld.withUnsafeMutableBufferPointer { tb in
                let o = ob, r = rb, t = tb
                DispatchQueue.concurrentPerform(iterations: workers) { _ in
                    while true {
                        lock.lock(); let i = next; next += 1; lock.unlock()
                        if i >= copies.count || progress?.isCancelled == true { return }
                        let c = copies[i]
                        // 替换：先完整拷到临时名，成功后才替换旧项目；拷贝失败 / 取消时旧项目不受影响
                        let target = c.replace ? replaceTempURL(in: dir) : c.dst
                        do {
                            try copyItem(c.src, to: target, progress: progress, size: sizes[i])
                            if c.replace {
                                do { t[i] = try commitReplace(tmp: target, dst: c.dst) }
                                catch { try? fm.removeItem(at: target); throw FBError("无法替换已有项目（\(error.localizedDescription)）") }
                            }
                        } catch { o[i] = "「\(c.src.lastPathComponent)」：\(error.localizedDescription)" }
                        r[i] = true
                        progress?.step()
                    }
                }
            } } }
            for (i, c) in copies.enumerated() where ran[i] {
                if let e = out[i] { if progress?.isCancelled != true { res.errs.append(e) } } else {
                    res.copied.append(c.dst)
                    if let old = trashedOld[i] { res.replaced.append((c.dst, old)) }
                }
            }
            if progress?.isCancelled == true { res.cancelled = true }
        }
        return res
    }
    /// 替换用的临时位置：和目标在同一文件夹（同一卷），这样最后一步是同卷 rename
    static func replaceTempURL(in dir: URL) -> URL {
        dir.appendingPathComponent(".fb-replace-\(UUID().uuidString)")
    }
    /// 新项目已经完整放在 tmp：这时才把旧项目 dst 移到废纸篓，再把 tmp 改成正式名称。
    /// 改名失败时把旧项目从废纸篓放回原处（tmp 留给调用方处理）。返回旧项目在废纸篓中的位置（用于撤销）。
    @discardableResult static func commitReplace(tmp: URL, dst: URL) throws -> URL? {
        var out: NSURL?
        try fm.trashItem(at: dst, resultingItemURL: &out)
        let trashed = out as URL?
        if renamex_np(tmp.path, dst.path, UInt32(RENAME_EXCL)) != 0 {
            let e = errno
            if let t = trashed { try? fm.moveItem(at: t, to: dst) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(e), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(e))])
        }
        return trashed
    }
    static func lexists(_ p: String) -> Bool { var st = stat(); return lstat(p, &st) == 0 }
    static func isSymlink(_ u: URL) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: u.path)) != nil }

    /// 访达的 ⌥⌘ 拖放：在目标文件夹里制作替身（名称和原项目相同，重名时自动编号）
    static func makeAlias(_ u: URL, in dir: URL) throws -> URL {
        let data = try u.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        let dst = uniqueURL(in: dir, name: u.lastPathComponent, copy: false)
        try URL.writeBookmarkData(data, to: dst)
        return dst
    }
}

// MARK: - 拖放规则（左右栏、侧边栏、路径栏、访达都走这里）
enum DragMods {
    /// 测试时注入修饰键；平时读取真实键盘状态
    static var override: NSEvent.ModifierFlags?
    static var current: NSEvent.ModifierFlags { (override ?? NSEvent.modifierFlags).intersection([.command, .option, .shift, .control]) }
}
enum DropKind { case none, move, copy, alias
    var op: NSDragOperation { switch self { case .none: return []; case .move: return .move; case .copy: return .copy; case .alias: return .link } }
}
/// 访达：同一卷默认移动、跨卷默认拷贝；⌥ 拷贝；⌘ 移动；⌥⌘ 替身。拖回原文件夹、拖进自身无效。
func planDrop(_ urls: [URL], to target: URL) -> DropKind {
    guard let first = urls.first else { return .none }
    let t = target.standardizedFileURL.path
    if urls.contains(where: { let p = $0.standardizedFileURL.path; return p == t || t.hasPrefix(p + "/") }) { return .none }
    let f = DragMods.current
    if f.contains(.option) && f.contains(.command) { return .alias }
    if f.contains(.option) { return .copy }
    let move = f.contains(.command) || sameVolume(first, target)
    if move && urls.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == t }) { return .none }
    return move ? .move : .copy
}
func fileURLs(_ pb: NSPasteboard) -> [URL] {
    pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
}

// MARK: - 活动栏（访达行为：只有在某一栏里按下鼠标才切换，鼠标悬停、拖动经过、按键都不切换）
enum PaneFocus {
    /// 只有按下鼠标（左键、右键、其他键）才会切换活动栏
    static func switches(on t: NSEvent.EventType) -> Bool { t == .leftMouseDown || t == .rightMouseDown || t == .otherMouseDown }
    /// 窗口坐标 → 这一点所在的栏（按横向范围判断，标签栏、路径栏、内容区都算）
    static func pane(at p: NSPoint, in w: NSWindow, app: AppState) -> Int? {
        for i in 0..<(app.dual ? 2 : 1) {
            guard let v = app.keyView(i, in: w), v.window === w, !v.isHiddenOrHasHiddenAncestor else { continue }
            let box = (v is FBKeyView ? v : (v.enclosingScrollView ?? v))
            let r = box.convert(box.bounds, to: nil)
            if p.x >= r.minX && p.x < r.maxX && p.y >= r.minY - 2 && p.y <= r.maxY + 70 { return i }
        }
        return nil
    }
    /// 正在输入（就地重命名、搜索框、路径输入）时不抢焦点
    static func isEditingText(_ w: NSWindow) -> Bool { w.firstResponder is NSTextView }
    static func follow(_ e: NSEvent, app: AppState) {
        guard switches(on: e.type), app.dual, let w = e.window ?? NSApp.keyWindow, w.attachedSheet == nil else { return }
        let p = e.locationInWindow
        guard let i = pane(at: p, in: w, app: app) else { return }
        if e.type == .leftMouseDown && !e.modifierFlags.contains(.control) {
            // 左键：只切换活动栏，第一响应者交给被点的视图自己处理（文本框、列表等）
            if i != app.active, !isEditingText(w) { app.active = i }
            return
        }
        guard i != app.active || w.firstResponder !== app.keyView(i, in: w) else { return }
        if isEditingText(w) { return }
        app.active = i
        if let v = app.keyView(i, in: w), w.firstResponder !== v { w.makeFirstResponder(v) }
    }
}

// MARK: - 测试与基准：主线程卡顿探针
/// 后台线程每 5ms 往主线程投递一次，记录「投递 → 执行」的最大延迟 = 主线程最长阻塞
final class MainThreadProbe {
    private var running = true
    private let lock = NSLock()
    private(set) var maxGapMs = 0.0
    private var samples: [Double] = []
    func start() {
        Thread.detachNewThread { [self] in
            while true {
                lock.lock(); let r = running; lock.unlock()
                if !r { break }
                let t0 = CFAbsoluteTimeGetCurrent()
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { let d = (CFAbsoluteTimeGetCurrent() - t0) * 1000; self.lock.lock(); self.samples.append(d); if d > self.maxGapMs { self.maxGapMs = d }; self.lock.unlock(); sem.signal() }
                sem.wait()
                usleep(5000)
            }
        }
    }
    func stop() -> (max: Double, p99: Double, n: Int) {
        lock.lock(); running = false; let s = samples.sorted(); let m = maxGapMs; lock.unlock()
        let p99 = s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * 0.99))]
        return (m, p99, s.count)
    }
}

/// 把拖放类型换成拖放源允许的操作（按住 ⌘ 时系统只给 generic）
func dragOperation(_ kind: DropKind, _ info: NSDraggingInfo) -> NSDragOperation {
    let op = kind.op, m = info.draggingSourceOperationMask
    if kind == .none { return [] }
    if m.contains(op) { return op }
    if m.contains(.generic) { return .generic }
    return op
}

/// 文件夹显示名缓存：路径栏、标签页标题每次刷新都要用，直接查询会走 LaunchServices 读磁盘
private let displayNameLock = NSLock()
private var displayNameCache: [String: String] = [:]
func cachedDisplayName(_ path: String) -> String {
    displayNameLock.lock()
    if let n = displayNameCache[path] { displayNameLock.unlock(); return n }
    displayNameLock.unlock()
    let n = FileManager.default.displayName(atPath: path)
    displayNameLock.lock()
    if displayNameCache.count > 2000 { displayNameCache.removeAll() }
    displayNameCache[path] = n
    displayNameLock.unlock()
    return n
}
func resetDisplayNames() {
    displayNameLock.lock()
    displayNameCache.removeAll()
    displayNameLock.unlock()
}
