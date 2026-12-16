import Foundation
import AppKit

/// Git 文件状态徽章（轻量级、纯值类型，供列表视图直接绘制）
enum GitFileState: String, Equatable {
    case modified   // M: 已修改
    case added      // A: 已暂存新增
    case deleted    // D: 已删除
    case renamed    // R: 已重命名
    case untracked  // ?: 未跟踪
    case conflict   // !: 合并冲突
    case dirtyDir   // •: 子目录含变更

    var symbol: String {
        switch self {
        case .modified:  return "M"
        case .added:     return "A"
        case .deleted:   return "D"
        case .renamed:   return "R"
        case .untracked: return "?"
        case .conflict:  return "!"
        case .dirtyDir:  return "•"
        }
    }

    var label: String {
        switch self {
        case .modified:  return "已修改"
        case .added:     return "已新增"
        case .deleted:   return "已删除"
        case .renamed:   return "已重命名"
        case .untracked: return "未跟踪"
        case .conflict:  return "冲突"
        case .dirtyDir:  return "含变更"
        }
    }

    var color: NSColor {
        switch self {
        case .modified:  return .systemOrange
        case .added:     return .systemGreen
        case .deleted:   return .systemRed
        case .renamed:   return .systemPurple
        case .untracked: return .secondaryLabelColor
        case .conflict:  return .systemRed
        case .dirtyDir:  return .systemOrange
        }
    }
}

/// 单个 Git 仓库的状态快照（挂在 TabChrome 上，避免触发整窗重绘）
struct GitRepoInfo: Equatable {
    let repoRoot: URL
    let resolvedRootPath: String
    let branch: String
    let detached: Bool
    /// 超过 500ms 超时或 git 不可用时降级为仅读 .git/HEAD
    let degraded: Bool
    let ahead: Int
    let behind: Int
    let stagedCount: Int
    let modifiedCount: Int
    let untrackedCount: Int
    let conflictCount: Int
    /// 键为相对 repoRoot 的路径（如 "src/App.swift"）
    let fileStates: [String: GitFileState]
    /// 含变更文件的所有祖先目录相对路径（如 "src", "src/ui"）
    let dirtyDirs: Set<String>

    var totalChanges: Int { stagedCount + modifiedCount + untrackedCount + conflictCount }

    var summaryText: String {
        if degraded { return "仅分支（大仓库降级）" }
        if totalChanges == 0 { return "工作区干净" }
        var parts: [String] = []
        if conflictCount > 0 { parts.append("\(conflictCount) 冲突") }
        if stagedCount > 0 { parts.append("\(stagedCount) 已暂存") }
        if modifiedCount > 0 { parts.append("\(modifiedCount) 修改") }
        if untrackedCount > 0 { parts.append("\(untrackedCount) 未跟踪") }
        return parts.joined(separator: " · ")
    }

    /// O(1) 查询指定文件或目录的 Git 状态徽章
    func state(for url: URL, isDir: Bool) -> GitFileState? {
        guard !degraded else { return nil }
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = resolvedRootPath == "/" ? "/" : resolvedRootPath + "/"
        guard p.hasPrefix(prefix) else { return nil }
        let rel = String(p.dropFirst(prefix.count))
        guard !rel.isEmpty else { return nil }
        if let direct = fileStates[rel] { return direct }
        if isDir && dirtyDirs.contains(rel) { return .dirtyDir }
        return nil
    }
}

/// 轻量 Git 仓库探测与状态解析引擎（零第三方依赖，仅调用系统 /usr/bin/git 或直接读 .git/HEAD）
enum GitStatusEngine {
    static let gitBinary = "/usr/bin/git"

    /// 向上探测 .git（兼容普通仓库目录和 worktree/submodule 的 .git 文件），不跨出 /Volumes/<vol> 或 /
    static func findRepoRoot(for dir: URL) -> (root: URL, gitDir: URL)? {
        let fm = FileManager.default
        var cur = dir.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: cur.path, isDirectory: &isDir), !isDir.boolValue {
            cur = cur.deletingLastPathComponent()
        }
        // 最多向上走 64 层，防止异常符号链接循环
        for _ in 0..<64 {
            let dotGit = cur.appendingPathComponent(".git")
            var gitIsDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &gitIsDir) {
                if gitIsDir.boolValue {
                    return (cur, dotGit)
                }
                // worktree / submodule: .git 是包含 "gitdir: <path>" 的文本文件
                if let text = try? String(contentsOf: dotGit, encoding: .utf8) {
                    for line in text.split(whereSeparator: { $0.isNewline }) {
                        let trimmed = line.trimmingCharacters(in: .whitespaces)
                        if trimmed.hasPrefix("gitdir:") {
                            let raw = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                            if !raw.isEmpty {
                                let resolved = raw.hasPrefix("/")
                                    ? URL(fileURLWithPath: raw).standardizedFileURL
                                    : cur.appendingPathComponent(raw).standardizedFileURL
                                return (cur, resolved)
                            }
                        }
                    }
                }
            }
            let parent = cur.deletingLastPathComponent()
            if parent.path == cur.path || parent.path == "/Volumes" { break }
            cur = parent
        }
        return nil
    }

    /// 零子进程开销：直接读取 .git/HEAD 获取当前分支名或分离头指针短哈希（< 0.1ms）
    static func readHeadBranch(gitDir: URL) -> (branch: String, detached: Bool)? {
        let headURL = gitDir.appendingPathComponent("HEAD")
        guard let raw = try? String(contentsOf: headURL, encoding: .utf8) else { return nil }
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        if line.hasPrefix("ref:") {
            let ref = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
            if ref.hasPrefix("refs/heads/") {
                return (String(ref.dropFirst("refs/heads/".count)), false)
            }
            if ref.hasPrefix("refs/tags/") {
                return (String(ref.dropFirst("refs/tags/".count)), true)
            }
            return (ref, false)
        }
        // 分离 HEAD（commit SHA）
        return (String(line.prefix(7)), true)
    }

    /// 反转义 git porcelain 在启用 core.quotepath 时输出的 C 风格引号路径
    static func unquoteGitPath(_ raw: String) -> String {
        guard raw.count >= 2, raw.first == "\"", raw.last == "\"" else { return raw }
        let inner = Array(raw.dropFirst().dropLast())
        var bytes: [UInt8] = []
        bytes.reserveCapacity(inner.count)
        var i = 0
        while i < inner.count {
            let ch = inner[i]
            if ch == "\\", i + 1 < inner.count {
                let next = inner[i + 1]
                switch next {
                case "n": bytes.append(0x0A); i += 2
                case "r": bytes.append(0x0D); i += 2
                case "t": bytes.append(0x09); i += 2
                case "\"": bytes.append(0x22); i += 2
                case "\\": bytes.append(0x5C); i += 2
                case "0"..."7":
                    var val: UInt8 = 0
                    var k = 0
                    while k < 3, i + 1 + k < inner.count,
                          let d = inner[i + 1 + k].asciiValue, d >= 0x30, d <= 0x37 {
                        val = val &* 8 &+ (d - 0x30)
                        k += 1
                    }
                    bytes.append(val)
                    i += 1 + k
                default:
                    bytes.append(contentsOf: String(next).utf8)
                    i += 2
                }
            } else {
                bytes.append(contentsOf: String(ch).utf8)
                i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 解析 `git status --porcelain=v1 -b --untracked-files=normal` 输出
    static func parsePorcelain(_ output: String, repoRoot: URL, fallbackBranch: (branch: String, detached: Bool)? = nil) -> GitRepoInfo {
        var branch = fallbackBranch?.branch ?? "HEAD"
        var detached = fallbackBranch?.detached ?? false
        var ahead = 0, behind = 0
        var stagedCount = 0, modifiedCount = 0, untrackedCount = 0, conflictCount = 0
        var fileStates: [String: GitFileState] = [:]
        var dirtyDirs = Set<String>()

        func markAncestors(_ rel: String) {
            var cur = rel
            while let slash = cur.lastIndex(of: "/") {
                cur = String(cur[..<slash])
                if cur.isEmpty || !dirtyDirs.insert(cur).inserted { break }
            }
        }

        for rawLine in output.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine)
            if line.hasPrefix("## ") {
                let header = String(line.dropFirst(3))
                if header.hasPrefix("HEAD (no branch)") {
                    detached = true
                    if let fb = fallbackBranch { branch = fb.branch }
                } else {
                    var b = header
                    for prefix in ["No commits yet on ", "Initial commit on "] {
                        if b.hasPrefix(prefix) { b = String(b.dropFirst(prefix.count)); break }
                    }
                    if let bracket = b.range(of: " [") {
                        let meta = b[bracket.upperBound...]
                        if let r = meta.range(of: "ahead ") {
                            ahead = Int(meta[r.upperBound...].prefix(while: \.isNumber)) ?? 0
                        }
                        if let r = meta.range(of: "behind ") {
                            behind = Int(meta[r.upperBound...].prefix(while: \.isNumber)) ?? 0
                        }
                        b = String(b[..<bracket.lowerBound])
                    }
                    if let dots = b.range(of: "...") {
                        b = String(b[..<dots.lowerBound])
                    }
                    if !b.isEmpty { branch = b; detached = false }
                }
                continue
            }

            guard line.count >= 4 else { continue }
            let chars = Array(line)
            let x = chars[0], y = chars[1]
            var pathPart = String(chars[3...])
            if (x == "R" || x == "C" || y == "R" || y == "C"), let arrow = pathPart.range(of: " -> ") {
                pathPart = String(pathPart[arrow.upperBound...])
            }
            var rel = unquoteGitPath(pathPart)
            while rel.hasSuffix("/") && rel.count > 1 { rel.removeLast() }
            guard !rel.isEmpty else { continue }

            let state: GitFileState
            let isConflict = (x == "U" || y == "U") || (x == "A" && y == "A") || (x == "D" && y == "D")
            if isConflict {
                state = .conflict
                conflictCount += 1
            } else if x == "?" && y == "?" {
                state = .untracked
                untrackedCount += 1
            } else if x == "!" && y == "!" {
                continue
            } else {
                if x != " " && x != "?" { stagedCount += 1 }
                if y != " " && y != "?" { modifiedCount += 1 }
                if x == "R" || y == "R" { state = .renamed }
                else if x == "D" || y == "D" { state = .deleted }
                else if x == "A" && y == " " { state = .added }
                else { state = .modified }
            }

            fileStates[rel] = state
            markAncestors(rel)
        }

        let resolved = repoRoot.standardizedFileURL.resolvingSymlinksInPath().path
        return GitRepoInfo(
            repoRoot: repoRoot.standardizedFileURL,
            resolvedRootPath: resolved,
            branch: branch,
            detached: detached,
            degraded: false,
            ahead: ahead,
            behind: behind,
            stagedCount: stagedCount,
            modifiedCount: modifiedCount,
            untrackedCount: untrackedCount,
            conflictCount: conflictCount,
            fileStates: fileStates,
            dirtyDirs: dirtyDirs
        )
    }

    /// 构造降级快照（仅显示 .git/HEAD 分支名，不含文件状态）
    static func degradedInfo(repoRoot: URL, gitDir: URL) -> GitRepoInfo? {
        guard let head = readHeadBranch(gitDir: gitDir) else { return nil }
        return GitRepoInfo(
            repoRoot: repoRoot.standardizedFileURL,
            resolvedRootPath: repoRoot.standardizedFileURL.resolvingSymlinksInPath().path,
            branch: head.branch,
            detached: head.detached,
            degraded: true,
            ahead: 0,
            behind: 0,
            stagedCount: 0,
            modifiedCount: 0,
            untrackedCount: 0,
            conflictCount: 0,
            fileStates: [:],
            dirtyDirs: []
        )
    }

    /// 同步在后台线程执行 git status；超过 timeout（默认 500ms）自动中止进程并降级为仅读 .git/HEAD
    static func fetchStatus(for dir: URL, timeout: TimeInterval = 0.5, isCancelled: @escaping () -> Bool = { false }) -> GitRepoInfo? {
        guard !isCancelled(), let found = findRepoRoot(for: dir) else { return nil }
        if isCancelled() { return nil }

        guard FileManager.default.isExecutableFile(atPath: gitBinary) else {
            return degradedInfo(repoRoot: found.root, gitDir: found.gitDir)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: gitBinary)
        proc.arguments = [
            "-C", found.root.path,
            "-c", "core.quotepath=false",
            "--no-optional-locks",
            "status", "--porcelain=v1", "-b", "--untracked-files=normal"
        ]
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["LC_ALL"] = "C"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let dataLock = NSLock()
        var outData = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let d = outPipe.fileHandleForReading.readDataToEndOfFile()
            dataLock.lock(); outData = d; dataLock.unlock()
            readGroup.leave()
        }

        let doneSem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in doneSem.signal() }

        do {
            try proc.run()
        } catch {
            return degradedInfo(repoRoot: found.root, gitDir: found.gitDir)
        }

        let deadline = Date().addingTimeInterval(max(0.01, timeout))
        var finished = false
        while true {
            if isCancelled() {
                if proc.isRunning { proc.terminate() }
                return nil
            }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let step = min(0.05, remaining)
            if doneSem.wait(timeout: .now() + step) == .success {
                finished = true
                break
            }
        }

        if !finished {
            if proc.isRunning { proc.terminate() }
            // 超过 500ms：安全中止 git 进程并降级为仅读 .git/HEAD
            return degradedInfo(repoRoot: found.root, gitDir: found.gitDir)
        }

        if isCancelled() { return nil }
        _ = readGroup.wait(timeout: .now() + 0.2)
        guard proc.terminationStatus == 0 else {
            return degradedInfo(repoRoot: found.root, gitDir: found.gitDir)
        }

        dataLock.lock()
        let str = String(data: outData, encoding: .utf8) ?? ""
        dataLock.unlock()
        let head = readHeadBranch(gitDir: found.gitDir)
        return parsePorcelain(str, repoRoot: found.root, fallbackBranch: head)
    }
}

/// 每个标签页独立的 Git 状态调度器：
/// - 默认尾随防抖 1.5 秒（合并 FSEvents 连续写入与快速翻目录），后台 utility 低优先级执行
/// - 关闭开关、切换出仓库或标签页销毁时立即取消进行中的探测
final class GitStatusController {
    private static let queue = DispatchQueue(label: "filebutler.gitstatus", qos: .utility, attributes: .concurrent)
    private let lock = NSLock()
    private var generation = 0
    private var pendingWork: DispatchWorkItem?
    private var lastRepoRootPath: String?

    deinit { cancel() }

    func cancel() {
        lock.lock()
        generation += 1
        pendingWork?.cancel()
        pendingWork = nil
        lock.unlock()
    }

    func schedule(dir: URL, enabled: Bool, immediate: Bool = false, debounce: TimeInterval = 1.5, onUpdate: @escaping (GitRepoInfo?) -> Void) {
        lock.lock()
        generation += 1
        let gen = generation
        pendingWork?.cancel()
        pendingWork = nil
        if !enabled { lastRepoRootPath = nil }
        lock.unlock()

        guard enabled else {
            DispatchQueue.main.async { onUpdate(nil) }
            return
        }

        let isCancelled: () -> Bool = { [weak self] in
            guard let self = self else { return true }
            self.lock.lock(); defer { self.lock.unlock() }
            return self.generation != gen
        }

        let target = dir.standardizedFileURL
        // 第一阶段：极轻量的 .git 路径探测（不启动任何子进程），不在仓库里时立即清空状态栏
        Self.queue.async { [weak self] in
            guard let self = self, !isCancelled() else { return }
            guard let found = GitStatusEngine.findRepoRoot(for: target) else {
                self.lock.lock(); self.lastRepoRootPath = nil; self.lock.unlock()
                DispatchQueue.main.async {
                    if !isCancelled() { onUpdate(nil) }
                }
                return
            }

            let rootPath = found.root.standardizedFileURL.resolvingSymlinksInPath().path
            self.lock.lock()
            let repoChanged = self.lastRepoRootPath != rootPath
            self.lastRepoRootPath = rootPath
            self.lock.unlock()

            // 刚进入新仓库时先用 <0.1ms 的 .git/HEAD 占位显示分支名，再等 1.5s 防抖后跑完整状态
            if repoChanged, let headOnly = GitStatusEngine.degradedInfo(repoRoot: found.root, gitDir: found.gitDir) {
                DispatchQueue.main.async {
                    if !isCancelled() { onUpdate(headOnly) }
                }
            }

            let work = DispatchWorkItem { [weak self] in
                guard self != nil, !isCancelled() else { return }
                let info = GitStatusEngine.fetchStatus(for: target, timeout: 0.5, isCancelled: isCancelled)
                if isCancelled() { return }
                DispatchQueue.main.async {
                    if !isCancelled() { onUpdate(info) }
                }
            }
            self.lock.lock()
            if self.generation == gen {
                self.pendingWork = work
                self.lock.unlock()
                let delay = immediate ? 0.0 : max(1.5, debounce)
                Self.queue.asyncAfter(deadline: .now() + delay, execute: work)
            } else {
                self.lock.unlock()
            }
        }
    }
}

extension Notification.Name {
    static let fbGitStatusSettingChanged = Notification.Name("fbGitStatusSettingChanged")
    static let fbGitStatusUpdated = Notification.Name("fbGitStatusUpdated")
}
