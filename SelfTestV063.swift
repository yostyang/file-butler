import AppKit
import Foundation
import CoreServices
import SQLite3

/// v0.6.3 / v0.7 自测：目录监视能在约 1 秒内看到外部对当前文件夹的改动（原地写入、原子保存、新建、删除），
/// 分栏视图打开的子文件夹和双栏里同一份目录也会更新。只在 /tmp/fb-test 里操作。
extension SelfTest {
    static func v063(root: URL, report: (String, Bool, String) -> Void) {
        func check(_ n: String, _ ok: Bool, _ note: String = "") { report(n, ok, note) }
        let fm = FileManager.default
        func waitUntil(_ timeout: TimeInterval, _ pred: () -> Bool) -> TimeInterval? {
            let start = Date()
            let end = start.addingTimeInterval(timeout)
            while Date() < end {
                if pred() { return Date().timeIntervalSince(start) }
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            }
            return pred() ? Date().timeIntervalSince(start) : nil
        }
        func item(_ tab: TabModel, _ name: String) -> FileItem? { tab.items.first { $0.name == name } }
        func sizeOf(_ tab: TabModel, _ name: String) -> Int64? { item(tab, name)?.size }

        // 纯函数：哪些事件该触发刷新（/tmp 与 /private/tmp 视为同一路径；未打开的子目录忽略）
        let dir = "/tmp/fb-watch-rel"
        check("目录监视：当前文件夹里的文件改动是相关事件",
              folderWatchIsRelevant(eventPath: dir + "/note.txt", flags: 0, roots: [dir]))
        check("目录监视：/tmp 与 /private/tmp 视为同一个文件夹",
              folderWatchIsRelevant(eventPath: "/private/tmp/fb-watch-rel/note.txt", flags: 0, roots: ["/tmp/fb-watch-rel"]))
        check("目录监视：未打开的子文件夹里的改动不触发重读",
              !folderWatchIsRelevant(eventPath: dir + "/sub/inner.txt", flags: 0, roots: [dir]))
        check("目录监视：分栏视图已打开的子文件夹里的改动是相关事件",
              folderWatchIsRelevant(eventPath: dir + "/sub/inner.txt", flags: 0, roots: [dir, dir + "/sub"]))
        check("目录监视：必须整树扫描的标志始终触发刷新",
              folderWatchIsRelevant(eventPath: dir + "/sub/deep/x", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs), roots: [dir]))

        let W = root.appendingPathComponent("watch")
        try? fm.removeItem(at: W)
        do {
            try fm.createDirectory(at: W.appendingPathComponent("sub"), withIntermediateDirectories: true)
            try "v1".write(to: W.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
            try "inner1".write(to: W.appendingPathComponent("sub/inner.txt"), atomically: true, encoding: .utf8)
        } catch { check("目录监视：准备测试文件夹", false, error.localizedDescription); return }

        // 资源值缓存：外部原地改写后，makeItem 必须读到新的大小（以前会命中旧缓存）
        let note = W.appendingPathComponent("note.txt")
        let beforeCache = makeItem(note)
        do {
            let h = try FileHandle(forWritingTo: note)
            try h.seekToEnd()
            h.write("CACHE".data(using: .utf8)!)
            try h.close()
        } catch { check("目录监视：缓存测试写入", false, error.localizedDescription) }
        let afterCache = makeItem(note)
        check("读取属性：原地改写后立刻读到新的大小（不走旧缓存）",
              afterCache.size > beforeCache.size && afterCache.size == (try? FileManager.default.attributesOfItem(atPath: note.path)[.size] as? NSNumber)?.int64Value,
              "前 \(beforeCache.size) → 后 \(afterCache.size)")
        try? "v1".write(to: note, atomically: true, encoding: .utf8)

        let app = AppState()
        let tab = app.panes[0].tab
        let tab2 = app.panes[1].tab
        tab.viewMode = .list
        tab.navigate(W)
        guard let tInit = waitUntil(2.0, { item(tab, "note.txt") != nil }) else {
            check("目录监视：打开测试文件夹后列出 note.txt", false, "2 秒内没有出现")
            return
        }
        check("目录监视：打开测试文件夹后列出 note.txt", true, String(format: "%.2fs", tInit))

        // 1) 原地写入（DispatchSource 对这种情况不发事件；这是本次修复的主路径）
        let size1 = sizeOf(tab, "note.txt") ?? 0
        do {
            let h = try FileHandle(forWritingTo: note)
            try h.seekToEnd()
            h.write("APPENDED".data(using: .utf8)!)
            try h.close()
        } catch { check("目录监视：原地写入", false, error.localizedDescription) }
        if let dt = waitUntil(1.0, { (sizeOf(tab, "note.txt") ?? 0) > size1 }) {
            let now = sizeOf(tab, "note.txt") ?? 0
            check("目录监视：原地改文件后 1 秒内更新大小 / 修改时间", true, String(format: "%.2fs，%d → %d 字节", dt, size1, now))
        } else {
            check("目录监视：原地改文件后 1 秒内更新大小 / 修改时间", false, "仍是 \(sizeOf(tab, "note.txt") ?? -1) 字节")
        }

        // 2) 原子保存（写临时文件再改名，编辑器常用）
        let atomicBody = "atomic-save-content-xxxxxxxx"
        try? atomicBody.write(to: note, atomically: true, encoding: .utf8)
        let atomicSize = Int64(atomicBody.data(using: .utf8)!.count)
        if let dt = waitUntil(1.0, { sizeOf(tab, "note.txt") == atomicSize }) {
            check("目录监视：原子保存后 1 秒内更新大小", true, String(format: "%.2fs，%d 字节", dt, atomicSize))
        } else {
            check("目录监视：原子保存后 1 秒内更新大小", false, "现在 \(sizeOf(tab, "note.txt") ?? -1) 字节，期望 \(atomicSize)")
        }

        // 3) 新建
        let created = W.appendingPathComponent("created.txt")
        try? "new-file".write(to: created, atomically: true, encoding: .utf8)
        if let dt = waitUntil(1.0, { item(tab, "created.txt") != nil }) {
            check("目录监视：新建文件后 1 秒内出现在列表里", true, String(format: "%.2fs", dt))
        } else {
            check("目录监视：新建文件后 1 秒内出现在列表里", false)
        }

        // 4) 删除
        try? fm.removeItem(at: created)
        if let dt = waitUntil(1.0, { item(tab, "created.txt") == nil }) {
            check("目录监视：删除文件后 1 秒内从列表里消失", true, String(format: "%.2fs", dt))
        } else {
            check("目录监视：删除文件后 1 秒内从列表里消失", false)
        }

        // 列表 / 图标 / 画廊共用同一份已更新的 items；预览栏读 selectedItems 的大小和修改时间
        tab.selection = [note]
        let previewSize = tab.selectedItems.first?.size
        check("预览 / 选中项：读到的是刷新后的大小", previewSize == atomicSize, "选中项 \(previewSize ?? -1) 字节，文件 \(atomicSize) 字节")
        var viewOK = true
        for m in [ViewMode.list, .icon, .gallery] {
            tab.viewMode = m
            if sizeOf(tab, "note.txt") != atomicSize { viewOK = false }
        }
        check("列表 / 图标 / 画廊视图共用刷新后的目录数据", viewOK)

        // 双栏：另一栏打开同一个文件夹，也应在 1 秒内看到改动
        tab2.viewMode = .list
        tab2.navigate(W)
        guard waitUntil(2.0, { item(tab2, "note.txt") != nil }) != nil else {
            check("目录监视：双栏另一栏打开同一文件夹", false); return
        }
        do {
            let h = try FileHandle(forWritingTo: note)
            try h.seekToEnd()
            h.write("PANE2".data(using: .utf8)!)
            try h.close()
        } catch { check("目录监视：双栏写入", false, error.localizedDescription) }
        let expect2 = (try? FileManager.default.attributesOfItem(atPath: note.path)[.size] as? NSNumber)?.int64Value ?? -1
        let dtA = waitUntil(1.0, { sizeOf(tab, "note.txt") == expect2 })
        let dtB = waitUntil(1.0, { sizeOf(tab2, "note.txt") == expect2 })
        check("双栏：两栏都在 1 秒内更新同一文件的大小", dtA != nil && dtB != nil,
              String(format: "左栏 %@，右栏 %@，期望 %d", dtA.map { String(format: "%.2fs", $0) } ?? "超时", dtB.map { String(format: "%.2fs", $0) } ?? "超时", expect2))

        // 分栏视图：只监视第一栏时，子栏里的原地改写不会出现；现在应对 columnChain 里的文件夹生效
        let sub = W.appendingPathComponent("sub")
        let inner = sub.appendingPathComponent("inner.txt")
        let loader = ColumnLoader()
        tab.viewMode = .column
        tab.columnChain = [sub]
        tab.columnLoader = loader
        tab.reload()
        guard waitUntil(2.0, { (loader.lists[sub.path] ?? []).contains { $0.name == "inner.txt" } }) != nil else {
            check("分栏视图：右侧栏列出 inner.txt", false); return
        }
        let innerBefore = loader.lists[sub.path]?.first { $0.name == "inner.txt" }?.size ?? 0
        do {
            let h = try FileHandle(forWritingTo: inner)
            try h.seekToEnd()
            h.write("COL".data(using: .utf8)!)
            try h.close()
        } catch { check("分栏视图：写入子栏文件", false, error.localizedDescription) }
        if let dt = waitUntil(1.0, { (loader.lists[sub.path]?.first { $0.name == "inner.txt" }?.size ?? 0) > innerBefore }) {
            let now = loader.lists[sub.path]?.first { $0.name == "inner.txt" }?.size ?? 0
            check("分栏视图：已打开的子文件夹里原地改文件后 1 秒内更新", true, String(format: "%.2fs，%d → %d 字节", dt, innerBefore, now))
        } else {
            let now = loader.lists[sub.path]?.first { $0.name == "inner.txt" }?.size ?? -1
            check("分栏视图：已打开的子文件夹里原地改文件后 1 秒内更新", false, "仍是 \(now) 字节")
        }

        // 未打开的更深子目录：不应让当前列表无故重读（用 version 观察）
        let deep = W.appendingPathComponent("noise/deep")
        try? fm.createDirectory(at: deep, withIntermediateDirectories: true)
        _ = waitUntil(1.0, { item(tab, "noise") != nil })   // 新建 noise 文件夹是当前目录的直接子项，会刷新一次
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))  // 等这次刷新走完
        let ver = tab.version
        try? "zzz".write(to: deep.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        RunLoop.current.run(until: Date().addingTimeInterval(0.7))
        check("目录监视：未打开的子目录里改文件不会重读当前列表", tab.version == ver, "version \(ver) → \(tab.version)")

        tab.columnLoader = nil
        tab.columnChain = []
        tab.viewMode = .list
        try? fm.removeItem(at: W)

        // ===== v0.7：置顶文件夹 + 保存布局 =====
        let V7 = root.appendingPathComponent("v07")
        let pA = V7.appendingPathComponent("深层/项目A"), pB = V7.appendingPathComponent("素材盘/Seed"), pC = V7.appendingPathComponent("归档")
        try? fm.removeItem(at: V7)
        for d in [pA, pB, pC] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }

        app.pinnedFolders = []; Settings.pinnedFolders = []
        app.pinFolder(pA)
        app.pinFolder(pB, alias: "剪辑素材")
        app.pinFolder(pA)   // 重复置顶不产生重复项
        check("置顶文件夹：加入与按路径去重", app.pinnedFolders.count == 2 && app.isPinned(pA) && app.isPinned(pB), "\(app.pinnedFolders.map { $0.displayName })")
        check("置顶文件夹：支持自定义显示名", app.pinnedFolders[0].displayName == "项目A" && app.pinnedFolders[1].displayName == "剪辑素材")
        app.movePinnedFolder(app.pinnedFolders[1], by: -1)
        check("置顶文件夹：上移 / 下移调整顺序并持久化", app.pinnedFolders.map { $0.displayName } == ["剪辑素材", "项目A"] && Settings.pinnedFolders.map { $0.displayName } == ["剪辑素材", "项目A"])
        app.renamePinnedFolder(app.pinnedFolders[0], to: "Seed 素材")
        check("置顶文件夹：重命名显示名", app.pinnedFolders[0].displayName == "Seed 素材")
        // 未装载外置盘上的置顶文件夹自动隐藏（只比较路径字符串，不读磁盘），记录保留
        let unmountedPin = PinnedFolder(path: "/Volumes/UnmountedDrive-v07/Raw", alias: "未挂载盘")
        app.pinnedFolders.append(unmountedPin)
        check("置顶文件夹：未装载外置盘上的记录自动隐藏但保留", app.pinnedFolders.count == 3 && app.visiblePinnedFolders.count == 2 && !app.visiblePinnedFolders.contains(where: { $0.path == unmountedPin.path }))
        // 命令面板能按原名和自定义显示名搜到置顶文件夹
        let snap = PaletteEngine.snapshot(app)
        let byAlias = PaletteEngine.rank("Seed 素材", commands: [], files: snap, app: app)
        check("置顶文件夹：命令面板可按自定义显示名命中", byAlias.first?.title == "Seed 素材" && byAlias.first?.kind == .folder, byAlias.map { $0.title }.joined(separator: "|"))
        app.unpinFolder(pA); app.unpinFolder(pB); app.unpinFolder(unmountedPin.url)
        check("置顶文件夹：取消置顶", app.pinnedFolders.isEmpty && Settings.pinnedFolders.isEmpty)

        // 保存布局：记录单/双栏、各栏多标签页路径、显示方式与排序，一键恢复
        app.layouts = []; Settings.savedLayouts = []
        app.dual = true
        app.panes[0].tabs = [TabModel(path: pA, app: app, mode: .icon), TabModel(path: pC, app: app, mode: .column)]
        app.panes[0].current = 1
        app.panes[0].tabs[1].setSort(.size, asc: false)
        app.panes[1].tabs = [TabModel(path: pB, app: app, mode: .list)]
        app.panes[1].current = 0
        app.active = 1
        let layout = app.saveCurrentLayout(name: "剪辑")
        check("保存布局：记录双栏、多标签页、显示方式与排序并持久化",
              app.layouts.count == 1 && Settings.savedLayouts.count == 1 && layout.dual && layout.panes[0].tabs.count == 2 && layout.panes[0].current == 1 && layout.panes[1].tabs[0].path == pB.standardizedFileURL.path,
              layout.summary)
        // 切走：改成单栏、不同文件夹、不同视图
        app.dual = false
        app.panes[0].tabs = [TabModel(path: V7, app: app, mode: .gallery)]
        app.panes[0].current = 0
        // 一键恢复布局
        app.applyLayout(layout)
        check("保存布局：一键恢复双栏、各栏标签页、激活栏、显示方式与排序",
              app.dual && app.active == 1 && app.panes[0].tabs.count == 2 && app.panes[0].current == 1 &&
              samePath(app.panes[0].tab.path, pC) && app.panes[0].tab.viewMode == .column &&
              app.panes[0].tab.sortKey == .size && app.panes[0].tab.asc == false &&
              samePath(app.panes[1].tab.path, pB) && app.panes[1].tab.viewMode == .list,
              "dual=\(app.dual) p0=\(app.panes[0].tab.path.lastPathComponent)(\(app.panes[0].tab.viewMode.rawValue)) p1=\(app.panes[1].tab.path.lastPathComponent)")
        // 更新、重命名与缺失路径容错
        app.panes[1].tab.navigate(pA)
        app.updateLayout(layout)
        app.renameLayout(layout, to: "剪辑工作区")
        check("保存布局：用当前窗口状态更新与重命名",
              app.layouts.first?.name == "剪辑工作区" && app.layouts.first?.panes[1].tabs.first?.path == pA.standardizedFileURL.path)
        var broken = app.layouts[0]
        broken.panes[0].tabs.append(TabSnapshot(path: "/Volumes/Unmounted-v07/Missing", viewMode: "list", sortKey: "name", sortAsc: true))
        app.alert = nil
        app.applyLayout(broken)
        check("保存布局：含未装载或不存在路径时打开其余可用标签页并提示",
              app.panes[0].tabs.count == 2 && app.alert?.title == "部分布局路径未打开")
        app.alert = nil
        app.removeLayout(app.layouts[0])
        check("保存布局：删除布局", app.layouts.isEmpty && Settings.savedLayouts.isEmpty)
        try? fm.removeItem(at: V7)

        // 排序与分组性能回归：2000 个项目切换修改日期/大小/种类排序及按日期分组应在数毫秒内完成
        let now = Date()
        let kinds = ["文稿", "PNG 图像", "文件夹", "PDF 文稿"]
        var sample: [FileItem] = []
        sample.reserveCapacity(2000)
        for i in 0..<2000 {
            let u = URL(fileURLWithPath: "/tmp/fb-sort-\(i).txt")
            let nm = "文件_\(i % 97)_\(i).txt"
            let sz = Int64((i * 1049) % 10_000_000)
            let dt = now.addingTimeInterval(-Double((i * 3600) % (400 * 86400)))
            sample.append(FileItem(url: u, name: nm, isDir: i % 20 == 0, isPackage: false, size: sz,
                                   modified: dt, created: now, kind: kinds[i % 4], hidden: false, tags: []))
        }
        let tSort0 = CFAbsoluteTimeGetCurrent()
        _ = sortItems(sample, key: .date, asc: false)
        _ = sortItems(sample, key: .size, asc: false)
        _ = groupItems(sample, by: .date)
        _ = groupItems(sample, by: .size)
        let sortGroupMs = (CFAbsoluteTimeGetCurrent() - tSort0) * 1000
        check("性能：2000 项按日期/大小排序 + 按日期/大小分组 < 50ms", sortGroupMs < 50, String(format: "%.1fms", sortGroupMs))

        // 外接 U 盘 / SSD 识别自测：
        // 1) /Volumes 挂载点判定：排除软链接、隐藏目录、Recovery 等系统辅助卷、与 /Volumes 同 st_dev 的未挂载残留空目录；
        //    当 st_dev 不同（独立文件系统已挂载）时识别为有效外置卷（即使被 .skipHiddenVolumes 略过也能兜底发现）
        let fakeVolRoot = root.appendingPathComponent("FakeVolumes")
        let fakeUSB = fakeVolRoot.appendingPathComponent("YostSSD")
        let fakeRec = fakeVolRoot.appendingPathComponent("Recovery")
        let fakeHidden = fakeVolRoot.appendingPathComponent(".timemachine")
        let fakeLink = fakeVolRoot.appendingPathComponent("Macintosh HD")
        for d in [fakeUSB, fakeRec, fakeHidden] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try? fm.createSymbolicLink(at: fakeLink, withDestinationURL: URL(fileURLWithPath: "/"))
        var fSt = stat()
        let sameDev = stat(fakeVolRoot.path, &fSt) == 0 ? fSt.st_dev : 0
        check("外接磁盘识别：排除指向 / 的软链接、隐藏目录、Recovery 系统卷及未挂载同设备残留目录",
              !isMountedVolumeEntry(fakeLink, volumesDirDev: nil) &&
              !isMountedVolumeEntry(fakeHidden, volumesDirDev: nil) &&
              !isMountedVolumeEntry(fakeRec, volumesDirDev: nil) &&
              !isMountedVolumeEntry(fakeUSB, volumesDirDev: sameDev))
        check("外接磁盘识别：/Volumes 下独立设备号（st_dev != rootDev）的用户卷被识别为已挂载外置盘",
              isMountedVolumeEntry(fakeUSB, volumesDirDev: sameDev &+ 1))
        check("外接磁盘识别：freeSpace 支持容量回退（兼容 ExFAT / FAT32 / NTFS 外置盘）",
              (freeSpace(root) ?? 0) > 0)
        // 2) 插入外置盘后：volumes 列表更新，该盘上的置顶文件夹与最近访问自动恢复显示，命令面板可搜到该外置盘及「推出磁盘」命令
        let savedVols = app.volumes
        let extURL = URL(fileURLWithPath: "/Volumes/YostSSD")
        app.volumes = savedVols + [VolumeInfo(url: extURL, name: "YostSSD", free: 500 << 30, total: 1000 << 30, isExternal: true, isEjectable: true)]
        app.pinnedFolders = [PinnedFolder(path: "/Volumes/YostSSD/Project", alias: "SSD项目")]
        let volSnap = PaletteEngine.snapshot(app)
        let volCmds = PaletteEngine.commands(app)
        check("外接磁盘识别：插入外置盘后置顶项恢复显示，命令面板列出外置磁盘与推出命令",
              app.visiblePinnedFolders.count == 1 &&
              volSnap.contains(where: { $0.source == "外置磁盘" && $0.alias == "YostSSD" }) &&
              volCmds.contains(where: { $0.title == "推出磁盘：YostSSD" }))
        app.pinnedFolders = []
        app.volumes = savedVols
        try? fm.removeItem(at: fakeVolRoot)

        // v0.7.2 自测：旋转替换保留访达标签、操作足迹文案、分栏缓存清理
        let rotFile = root.appendingPathComponent("rot-tag.txt")
        let rotTmp = root.appendingPathComponent(".rot-tmp.txt")
        try? "old".write(to: rotFile, atomically: true, encoding: .utf8)
        try? "new".write(to: rotTmp, atomically: true, encoding: .utf8)
        try? FileOps.setTags(rotFile, ["蓝色"])
        if let _ = try? QuickActions.swapIn(rotTmp, for: rotFile) {
            let keptTags = FileOps.readTags(rotFile)
            check("快速操作：swapIn 替换后保留原文件访达标签", keptTags.contains("蓝色"), "\(keptTags)")
            if let t = QuickActions.lastTrashed, t.path.contains("/.Trash") { try? fm.removeItem(at: t) }
        } else {
            check("快速操作：swapIn 替换后保留原文件访达标签", false, "swapIn 失败")
        }
        try? fm.removeItem(at: rotFile)
        let u1 = URL(fileURLWithPath: "/tmp/a.txt"), u2 = URL(fileURLWithPath: "/tmp/b.txt")
        check("操作足迹：UndoOp 摘要文案与图标可读",
              UndoOp.rename(u1, u2).summary.contains("a.txt") && UndoOp.renamedBatch([(u1, u2)]).summary.contains("批量重命名 1"),
              UndoOp.rename(u1, u2).summary)
        let cl = ColumnLoader()
        cl.lists = ["/a": [], "/b": [], "/c": []]
        cl.prune(keeping: ["/b"])
        check("分栏缓存：离开分栏链后释放旧目录缓存", cl.lists.count == 1 && cl.lists["/b"] != nil, "\(cl.lists.keys.sorted())")
        check("缩略图类型识别：MP4/MOV/LRF/图片/PDF 显示封面，普通文本与压缩包不生成缩略图",
              isVisualThumbFile(URL(fileURLWithPath: "/tmp/DJI_0001.MP4")) &&
              isVisualThumbFile(URL(fileURLWithPath: "/tmp/DJI_0001.LRF")) &&
              isVisualThumbFile(URL(fileURLWithPath: "/tmp/a.mov")) &&
              isVisualThumbFile(URL(fileURLWithPath: "/tmp/b.heic")) &&
              isVisualThumbFile(URL(fileURLWithPath: "/tmp/c.pdf")) &&
              !isVisualThumbFile(URL(fileURLWithPath: "/tmp/d.txt")) &&
              !isVisualThumbFile(URL(fileURLWithPath: "/tmp/e.zip")))

        // ===== v0.8 自测：富预览（代码高亮/Markdown/CSV/ZIP）、图片批处理、重复文件检测 =====
        let V8 = root.appendingPathComponent("v08")
        try? fm.removeItem(at: V8)
        try? fm.createDirectory(at: V8, withIntermediateDirectories: true)
        check("富预览类型识别：Markdown / CSV / ZIP / 代码与配置文件",
              RichPreviewKind.detect(URL(fileURLWithPath: "/tmp/a.md")) == .markdown &&
              RichPreviewKind.detect(URL(fileURLWithPath: "/tmp/a.csv")) == .csv(",") &&
              RichPreviewKind.detect(URL(fileURLWithPath: "/tmp/a.zip")) == .zip &&
              RichPreviewKind.detect(URL(fileURLWithPath: "/tmp/App.swift")) == .code("swift") &&
              RichPreviewKind.detect(URL(fileURLWithPath: "/tmp/Makefile")) == .code("shell"))
        let hi = CodeHighlighter.highlight("let x = \"hello\" // note", lang: "swift")
        check("代码语法高亮：输出带颜色属性且保留原文", hi.string == "let x = \"hello\" // note" && hi.attribute(.foregroundColor, at: 0, effectiveRange: nil) != nil)
        let mdBlocks = parseMarkdownBlocks("# 标题\n\n- 列表项\n\n```swift\nlet a = 1\n```\n")
        check("Markdown 块解析：标题、列表、代码块", mdBlocks.count == 3, "\(mdBlocks.count) 块")
        let csvRows = parseCSV("name,note\n\"张三\",\"a,b\"\n李四,ok\n")
        check("CSV 解析：正确处理含逗号的引号字段", csvRows.count == 3 && csvRows[1] == ["张三", "a,b"], "\(csvRows)")
        // ZIP 免解压内容列表
        let zFile = V8.appendingPathComponent("hello.txt")
        try? "hello-zip-content".write(to: zFile, atomically: true, encoding: .utf8)
        if let zipURL = try? FileOps.zip([zFile]) {
            let zRes = listZipEntries(zipURL)
            check("ZIP 免解压预览：列出压缩包内文件与大小", zRes.totalFiles >= 1 && zRes.entries.contains(where: { $0.name.hasSuffix("hello.txt") }), "\(zRes.entries.map { $0.name })")
        } else {
            check("ZIP 免解压预览：列出压缩包内文件与大小", false, "创建测试 zip 失败")
        }
        // 图片批量处理：转格式 + 缩放 + 水平翻转，保留原图
        let srcPNG = V8.appendingPathComponent("sample.png")
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.systemBlue.setFill(); NSRect(x: 0, y: 0, width: 200, height: 100).fill()
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: srcPNG)
        }
        var imgOpt = ImageBatchOptions()
        imgOpt.format = .jpeg; imgOpt.resizeMode = .percent; imgOpt.percent = 50; imgOpt.transform = .flipH
        let imgRes = ImageBatchProcessor.process([srcPNG], options: imgOpt)
        let outJPG = imgRes.created.first
        let outDims = outJPG.flatMap { mediaInfo($0).dims }
        check("图片批量处理：PNG → JPEG + 50% 缩放 + 翻转，生成新文件并保留原图",
              imgRes.errs.isEmpty && outJPG?.pathExtension.lowercased() == "jpg" && fm.fileExists(atPath: srcPNG.path) && outDims == "100 × 50",
              "out=\(outJPG?.lastPathComponent ?? "nil") dims=\(outDims ?? "nil") errs=\(imgRes.errs)")
        // 重复文件检测：内容完全一致的大于 4KB 文件归入同一组，同大小不同内容不误报
        let dupDataA = Data(repeating: 0x41, count: 16384)
        let dupDataB = Data(repeating: 0x42, count: 16384)
        let d1 = V8.appendingPathComponent("dup1.bin"), d2 = V8.appendingPathComponent("dup2.bin"), d3 = V8.appendingPathComponent("diff.bin")
        try? dupDataA.write(to: d1); try? dupDataA.write(to: d2); try? dupDataB.write(to: d3)
        let dupGroups = findDuplicateGroups([16384: [d1, d2, d3]], isCancelled: { false })
        check("重复文件检测：准确检出同内容重复文件且不误报同大小不同内容",
              dupGroups.count == 1 && dupGroups[0].urls.count == 2 && dupGroups[0].reclaimable == 16384,
              "groups=\(dupGroups.count) urls=\(dupGroups.first?.urls.map { $0.lastPathComponent } ?? [])")
        // 废纸篓合并读取：主盘 ~/.Trash 与外置盘 .Trashes/<uid> 合并列出
        let tMain = V8.appendingPathComponent("TrashMain"), tExt = V8.appendingPathComponent("TrashExt")
        try? fm.createDirectory(at: tMain, withIntermediateDirectories: true)
        try? fm.createDirectory(at: tExt, withIntermediateDirectories: true)
        try? "a".write(to: tMain.appendingPathComponent("local.txt"), atomically: true, encoding: .utf8)
        try? "b".write(to: tExt.appendingPathComponent("ssd_clip.mp4"), atomically: true, encoding: .utf8)
        let mergedTrash = loadMergedTrash(primary: tMain, extraDirs: [tExt], hidden: false)
        let mergedNames = Set(mergedTrash.items.map { $0.name })
        check("废纸篓合并视图：同时显示本机与外置盘废纸篓里的已删文件",
              mergedTrash.err == nil && mergedNames == ["local.txt", "ssd_clip.mp4"],
              "\(mergedNames.sorted())")
        try? fm.removeItem(at: V8)

        // ===== v0.9 自测：双栏目录对比与同步+撤销、SQLite 只读浏览、双文件 Diff、ZIP/TAR 单文件提取、跨目录文件架打包、分栏自适应列宽、开发/AI缓存识别 =====
        let V9 = root.appendingPathComponent("v09")
        try? fm.removeItem(at: V9)
        try? fm.createDirectory(at: V9, withIntermediateDirectories: true)

        // 1) 双栏目录对比与安全同步 + 单步撤销还原
        let syncL = V9.appendingPathComponent("SyncL"), syncR = V9.appendingPathComponent("SyncR")
        try? fm.createDirectory(at: syncL.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: syncR, withIntermediateDirectories: true)
        let tOld = Date(timeIntervalSince1970: 1_700_000_000)
        let tNew = Date(timeIntervalSince1970: 1_700_003_600)
        let lOnly = syncL.appendingPathComponent("sub/new_clip.txt")
        let lShared = syncL.appendingPathComponent("note.txt"), rShared = syncR.appendingPathComponent("note.txt")
        let lSame = syncL.appendingPathComponent("same.txt"), rSame = syncR.appendingPathComponent("same.txt")
        let rExtra = syncR.appendingPathComponent("keep_me.txt")
        try? "new-file".write(to: lOnly, atomically: true, encoding: .utf8)
        try? "updated-v2".write(to: lShared, atomically: true, encoding: .utf8)
        try? "old-v1".write(to: rShared, atomically: true, encoding: .utf8)
        try? "identical".write(to: lSame, atomically: true, encoding: .utf8)
        try? "identical".write(to: rSame, atomically: true, encoding: .utf8)
        try? "right-only".write(to: rExtra, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.modificationDate: tNew], ofItemAtPath: lShared.path)
        try? fm.setAttributes([.modificationDate: tOld], ofItemAtPath: rShared.path)
        try? fm.setAttributes([.modificationDate: tOld], ofItemAtPath: lSame.path)
        try? fm.setAttributes([.modificationDate: tOld], ofItemAtPath: rSame.path)

        let diffList = DirDiffEngine.compare(left: syncL, right: syncR, direction: .leftToRight, recursive: true, deleteExtraneous: false)
        let byRel = Dictionary(uniqueKeysWithValues: diffList.map { ($0.relPath, $0) })
        check("双栏目录对比：准确分类仅左栏、左栏较新、仅右栏与两侧一致，且默认不勾选删除右栏多余项",
              byRel["sub/new_clip.txt"]?.status == .onlyLeft &&
              byRel["note.txt"]?.status == .leftNewer &&
              byRel["same.txt"]?.status == .identical &&
              byRel["keep_me.txt"]?.status == .onlyRight &&
              byRel["keep_me.txt"]?.selected == false,
              "\(diffList.map { "\($0.relPath):\($0.status.rawValue)" })")

        let execRes = DirDiffEngine.execute(entries: diffList, leftRoot: syncL, rightRoot: syncR, direction: .leftToRight, deleteExtraneous: false)
        let syncedNote = (try? String(contentsOf: rShared, encoding: .utf8)) ?? ""
        check("双栏安全同步：新增子目录文件、覆盖旧版（旧版进废纸篓）且保留目标多余项",
              execRes.errs.isEmpty && execRes.copied == 1 && execRes.overwritten == 1 &&
              fm.fileExists(atPath: syncR.appendingPathComponent("sub/new_clip.txt").path) &&
              syncedNote == "updated-v2" && fm.fileExists(atPath: rExtra.path),
              "copied=\(execRes.copied) ow=\(execRes.overwritten) errs=\(execRes.errs)")

        if let syncUndo = execRes.undoOp, let inv = try? FileOps.undoWithInverse(syncUndo) {
            let revertedNote = (try? String(contentsOf: rShared, encoding: .utf8)) ?? ""
            check("双栏安全同步：单步撤销后移除新拷入子目录并将被覆盖文件无损还原为旧版",
                  !fm.fileExists(atPath: syncR.appendingPathComponent("sub").path) && revertedNote == "old-v1",
                  "reverted=\(revertedNote)")
            for t in inv.trashed where t.path.contains("/.Trash") { try? fm.removeItem(at: t) }
        } else {
            check("双栏安全同步：单步撤销后移除新拷入子目录并将被覆盖文件无损还原为旧版", false, "undo 失败")
        }

        // 2) SQLite 只读表浏览
        let dbURL = V9.appendingPathComponent("test.sqlite")
        var rawDB: OpaquePointer?
        if sqlite3_open(dbURL.path, &rawDB) == SQLITE_OK, let rawDB = rawDB {
            _ = sqlite3_exec(rawDB, "CREATE TABLE items (id INTEGER PRIMARY KEY, title TEXT NOT NULL, note TEXT); INSERT INTO items VALUES (1, '相机素材', NULL), (2, '工程备份', 'SSD');", nil, nil, nil)
            sqlite3_close(rawDB)
        }
        let sqlPage = SQLiteInspector.loadTable(dbURL)
        check("SQLite 只读预览：识别魔数、读取表结构主键与分页数据",
              RichPreviewKind.detect(dbURL) == .sqlite &&
              sqlPage.tables == ["items"] &&
              sqlPage.totalRows == 2 &&
              sqlPage.columns.first?.isPK == true &&
              sqlPage.rows.first == ["1", "相机素材", "NULL"],
              "tables=\(sqlPage.tables) rows=\(sqlPage.rows)")

        // 3) 双文本文件原生行级 Diff
        let textDiff = computeUnifiedDiff(oldText: "alpha\nold_line\nomega", newText: "alpha\nnew_a\nnew_b\nomega", contextLines: nil)
        check("双文件行级 Diff：基于 CollectionDifference 准确统计增删行",
              textDiff.addedCount == 2 && textDiff.removedCount == 1 &&
              textDiff.lines.contains(.removed(oldLine: 2, text: "old_line")) &&
              textDiff.lines.contains(.added(newLine: 2, text: "new_a")),
              "+\(textDiff.addedCount) -\(textDiff.removedCount)")

        // 4) ZIP / TAR 单文件提取与路径穿越防护 + 跨目录文件架打包 ZIP
        let dirA = V9.appendingPathComponent("DirA"), dirB = V9.appendingPathComponent("DirB"), extOut = V9.appendingPathComponent("ExtractOut")
        try? fm.createDirectory(at: dirA, withIntermediateDirectories: true)
        try? fm.createDirectory(at: dirB, withIntermediateDirectories: true)
        try? fm.createDirectory(at: extOut, withIntermediateDirectories: true)
        let fA = dirA.appendingPathComponent("same.txt"), fB = dirB.appendingPathComponent("same.txt"), fPick = dirB.appendingPathComponent("pick_me.md")
        try? "from-A".write(to: fA, atomically: true, encoding: .utf8)
        try? "from-B".write(to: fB, atomically: true, encoding: .utf8)
        try? "# Picked".write(to: fPick, atomically: true, encoding: .utf8)
        if let shelfZipURL = try? FileOps.zipToDirectory([fA, fB, fPick], in: V9) {
            let zEntries = listArchiveEntries(shelfZipURL, format: .zip)
            let extracted = (try? extractArchiveEntries(archive: shelfZipURL, format: .zip, entryNames: ["pick_me.md"], to: extOut)) ?? []
            var blockedTraversal = false
            do { _ = try extractArchiveEntries(archive: shelfZipURL, format: .zip, entryNames: ["../evil.txt"], to: extOut) }
            catch { blockedTraversal = true }
            check("文件架跨目录打包 ZIP 与归档单文件提取：同名自动避让、仅提取单文件并拦截 .. 路径穿越",
                  zEntries.totalFiles == 3 && extracted.count == 1 &&
                  (try? String(contentsOf: extracted[0], encoding: .utf8)) == "# Picked" &&
                  !fm.fileExists(atPath: extOut.appendingPathComponent("same.txt").path) &&
                  blockedTraversal,
                  "total=\(zEntries.totalFiles) extracted=\(extracted.map { $0.lastPathComponent }) blocked=\(blockedTraversal)")
        } else {
            check("文件架跨目录打包 ZIP 与归档单文件提取：同名自动避让、仅提取单文件并拦截 .. 路径穿越", false, "zipToDirectory 失败")
        }

        // TAR.GZ 归档识别与单文件提取
        let tarURL = V9.appendingPathComponent("bundle.tar.gz")
        let tp = Process()
        tp.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tp.currentDirectoryURL = dirB
        tp.arguments = ["-czf", tarURL.path, "same.txt", "pick_me.md"]
        try? tp.run(); tp.waitUntilExit()
        let tList = listArchiveEntries(tarURL, format: .tar)
        let tExtracted = (try? extractArchiveEntries(archive: tarURL, format: .tar, entryNames: ["same.txt"], to: extOut)) ?? []
        check("TAR 归档预览与单文件提取：识别 .tar.gz 并按需提取指定条目",
              RichPreviewKind.detect(tarURL) == .archive(.tar) && tList.totalFiles == 2 &&
              tExtracted.count == 1 && (try? String(contentsOf: tExtracted[0], encoding: .utf8)) == "from-B",
              "entries=\(tList.entries.map { $0.name })")

        // 5) 分栏自适应列宽计算
        let longItem = FileItem(url: URL(fileURLWithPath: "/tmp/超长文件名_DJI_20261213_4K60FPS_运动相机原始素材片段_0001.MP4"),
                                name: "超长文件名_DJI_20261213_4K60FPS_运动相机原始素材片段_0001.MP4",
                                isDir: false, isPackage: false, size: 100, modified: now, created: now, kind: "影片", hidden: false, tags: ["红色"])
        let autoW = ColumnLayout.autoFitWidth(for: [longItem])
        let overrideLayout = ColumnLayout(paneWidth: 900, columns: 2, preview: false, defaultWidth: 230, overrides: [0: autoW])
        check("分栏智能列宽：按最长文件名计算自适应宽度并更新分栏总宽",
              autoW > 280 && autoW <= ColumnLayout.maxColumnWidth && overrideLayout.widths == [autoW, 230],
              "autoW=\(autoW)")

        // 6) 开发与 AI 缓存目录识别 + 列表文件夹大小有界计算
        let hfDir = V9.appendingPathComponent(".cache/huggingface")
        let nmDir = V9.appendingPathComponent("web/node_modules")
        let rustProj = V9.appendingPathComponent("rust-app")
        let rustTarget = rustProj.appendingPathComponent("target")
        let plainTarget = V9.appendingPathComponent("plain/target")
        for d in [hfDir, nmDir, rustTarget, plainTarget] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try? "[package]".write(to: rustProj.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
        try? Data(repeating: 0x33, count: 8192).write(to: nmDir.appendingPathComponent("pkg.bin"))
        let szCalc = FolderSizeCache.computeSync(nmDir)
        check("开发与 AI 缓存识别 + 文件夹大小限流统计：准确识别 HuggingFace/node_modules/Cargo target 且不误报普通 target",
              detectDevCacheKind(hfDir)?.category == "AI 模型缓存" &&
              detectDevCacheKind(nmDir)?.category == "前端依赖" &&
              detectDevCacheKind(rustTarget)?.category == "Rust 构建缓存" &&
              detectDevCacheKind(plainTarget) == nil &&
              szCalc.bytes >= 8192 && !szCalc.capped,
              "bytes=\(szCalc.bytes)")

        // 7) 废纸篓右键菜单：文件与空白处均包含「清倒废纸篓…」，文件右键显示「立即删除…」而非「移到废纸篓」
        let trashTab = TabModel(path: app.trashURL, app: app, mode: .list)
        let trashSample = app.trashURL.appendingPathComponent("sample.mp4")
        let trashItemMenu = specTitles(contextSpec(app: app, tab: trashTab, pane: 0, urls: [trashSample]))
        let trashBgMenu = specTitles(contextSpec(app: app, tab: trashTab, pane: 0, urls: [], bgDir: app.trashURL))
        check("废纸篓右键菜单：文件与空白处均提供「清倒废纸篓…」，文件右键显示「立即删除…」而非「移到废纸篓」",
              trashItemMenu.contains("立即删除…") &&
              trashItemMenu.contains(where: { $0.contains("清倒废纸篓…") }) &&
              !trashItemMenu.contains("移到废纸篓") &&
              trashBgMenu.contains(where: { $0.contains("清倒废纸篓…") }),
              "item=\(trashItemMenu.prefix(8)) bg=\(trashBgMenu.prefix(4))")

        // ===== v0.9.1 自测：中文拼音搜索、自然语言条件解析、恢复关闭标签页、新建文件模板 =====
        check("中文拼音搜索：支持全拼、首字母与前缀匹配（命令面板与键入定位）",
              PinyinMatcher.matches("yusuan", in: "旅行预算.xlsx") &&
              PinyinMatcher.matches("lxys", in: "旅行预算.xlsx") &&
              PinyinMatcher.matches("ys", in: "旅行预算.xlsx") &&
              PinyinMatcher.matchesPrefix("lx", in: "旅行预算.xlsx") &&
              (PaletteEngine.score("jj", "剪辑素材") ?? 0) >= 500 &&
              !PinyinMatcher.matches("xyz", in: "旅行预算.xlsx"))

        let nl1 = parseNaturalQuery("上周的视频")
        let nl2 = parseNaturalQuery("今天 跑步 > 100MB 照片")
        let nl3 = parseNaturalQuery("普通文件名")
        check("本地自然语言搜索解析：将时间/类型/大小短语转为结构化筛选条件并保留剩余关键词",
              nl1?.highConfidence == true &&
              nl1?.criteria.contains(where: { $0.field == .modified && $0.number == 14 }) == true &&
              nl1?.criteria.contains(where: { $0.field == .kind && $0.kind == "public.movie" }) == true &&
              nl2?.criteria.count == 3 && nl2?.residualText == "跑步" &&
              nl3 == nil,
              "nl1=\(nl1?.summary ?? "nil") nl2=\(nl2?.summary ?? "nil")")

        // 恢复最近关闭的标签页（⇧⌘T）
        let tabDir = V9.appendingPathComponent("ClosedTabDir")
        try? fm.createDirectory(at: tabDir, withIntermediateDirectories: true)
        app.panes[0].closedTabs.removeAll()
        let beforeTabCount = app.panes[0].tabs.count
        app.openInNewTab(tabDir, pane: 0)
        app.panes[0].tab.viewMode = .icon
        app.closeTab(pane: 0)
        let closedRecorded = app.panes[0].tabs.count == beforeTabCount && app.panes[0].closedTabs.count == 1
        let reopened = app.reopenClosedTab(pane: 0)
        let restoredOK = reopened && app.panes[0].tabs.count == beforeTabCount + 1 &&
            samePath(app.panes[0].tab.path, tabDir) && app.panes[0].tab.viewMode == .icon
        check("恢复关闭标签页：⌘W 记录路径与视图模式，⇧⌘T 原位恢复", closedRecorded && restoredOK)
        app.closeTab(pane: 0)
        app.panes[0].closedTabs.removeAll()

        // 右键新建文件模板
        let nf1 = try? FileOps.newFile(in: tabDir, template: .markdown)
        let nf2 = try? FileOps.newFile(in: tabDir, template: .json)
        let nf3 = try? FileOps.newFile(in: tabDir, template: .markdown)
        check("新建文件模板：生成 Markdown/JSON 模板文件并自动避让重名",
              nf1?.lastPathComponent == "未命名.md" &&
              nf2?.lastPathComponent == "未命名.json" &&
              nf3 != nil && nf3?.lastPathComponent != nf1?.lastPathComponent &&
              ((try? String(contentsOf: nf2!, encoding: .utf8))?.contains("{") == true),
              "files=\([nf1, nf2, nf3].compactMap { $0?.lastPathComponent })")

        try? fm.removeItem(at: V9)

        // ===== v1.0.0 自测：轻量 Git 仓库探测、.git/HEAD 读取、porcelain 解析、超时降级与开关 =====
        let V10 = root.appendingPathComponent("v10_git")
        try? fm.removeItem(at: V10)
        try? fm.createDirectory(at: V10, withIntermediateDirectories: true)

        // 1) 非 Git 目录返回 nil（零子进程开销）
        let nonGit = V10.appendingPathComponent("plain_dir")
        try? fm.createDirectory(at: nonGit, withIntermediateDirectories: true)
        check("Git 状态：非仓库目录探测返回 nil", GitStatusEngine.findRepoRoot(for: nonGit) == nil)

        // 2) 解析 porcelain v1 输出（含分支、ahead/behind、各类状态、中文 C 转义路径、祖先目录标记）
        let fakeRoot = V10.appendingPathComponent("fake_repo")
        let samplePorcelain = """
        ## main...origin/main [ahead 2, behind 1]
        A  src/new.swift
         M src/ui/Views.swift
        R  old.txt -> docs/renamed.txt
        ?? "notes/\\344\\270\\255\\346\\226\\207.md"
        UU conflict.swift
        """
        let parsed = GitStatusEngine.parsePorcelain(samplePorcelain, repoRoot: fakeRoot)
        check("Git 状态：porcelain v1 完整解析分支/超前落后/文件状态/中文转义与脏目录传播",
              parsed.branch == "main" && parsed.ahead == 2 && parsed.behind == 1 &&
              parsed.stagedCount == 2 && parsed.modifiedCount == 1 && parsed.untrackedCount == 1 && parsed.conflictCount == 1 &&
              parsed.fileStates["src/new.swift"] == .added &&
              parsed.fileStates["src/ui/Views.swift"] == .modified &&
              parsed.fileStates["docs/renamed.txt"] == .renamed &&
              parsed.fileStates["notes/中文.md"] == .untracked &&
              parsed.fileStates["conflict.swift"] == .conflict &&
              parsed.dirtyDirs.contains("src") && parsed.dirtyDirs.contains("src/ui") && parsed.dirtyDirs.contains("notes"),
              "branch=\(parsed.branch) +\(parsed.ahead)/-\(parsed.behind) states=\(parsed.fileStates.count)")

        // 3) 真实临时 Git 仓库 + worktree 形式 .git 文件 + .git/HEAD 降级读取
        let repo = V10.appendingPathComponent("real_repo")
        let subDir = repo.appendingPathComponent("pkg/sub")
        try? fm.createDirectory(at: subDir, withIntermediateDirectories: true)
        func runGit(_ args: [String], in dir: URL) -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: GitStatusEngine.gitBinary)
            p.currentDirectoryURL = dir
            p.arguments = args
            p.standardOutput = Pipe(); p.standardError = Pipe()
            do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
        }
        if FileManager.default.isExecutableFile(atPath: GitStatusEngine.gitBinary),
           runGit(["init", "-b", "main"], in: repo) {
            _ = runGit(["config", "user.email", "test@local"], in: repo)
            _ = runGit(["config", "user.name", "Test"], in: repo)
            let tracked = subDir.appendingPathComponent("hello.swift")
            try? "let v = 1\n".write(to: tracked, atomically: true, encoding: .utf8)
            _ = runGit(["add", "."], in: repo)
            _ = runGit(["commit", "-m", "init"], in: repo)
            // 修改已跟踪文件并新增未跟踪文件
            try? "let v = 2\n".write(to: tracked, atomically: true, encoding: .utf8)
            let untracked = subDir.appendingPathComponent("draft.md")
            try? "# draft".write(to: untracked, atomically: true, encoding: .utf8)

            let found = GitStatusEngine.findRepoRoot(for: subDir)
            let head = found.flatMap { GitStatusEngine.readHeadBranch(gitDir: $0.gitDir) }
            let live = GitStatusEngine.fetchStatus(for: subDir, timeout: 2.0)
            let pkgDir = repo.appendingPathComponent("pkg")
            check("Git 状态：深层子目录向上探测 .git、读取 .git/HEAD 与实时 status 徽章",
                  found != nil && samePath(found!.root, repo) &&
                  head?.branch == "main" && head?.detached == false &&
                  live?.branch == "main" && live?.degraded == false &&
                  live?.state(for: tracked, isDir: false) == .modified &&
                  live?.state(for: untracked, isDir: false) == .untracked &&
                  live?.state(for: pkgDir, isDir: true) == .dirtyDir,
                  "branch=\(live?.branch ?? "nil") states=\(live?.fileStates ?? [:])")

            // 模拟 worktree .git 文件指向真实 gitdir
            let wt = V10.appendingPathComponent("worktree_mock")
            try? fm.createDirectory(at: wt, withIntermediateDirectories: true)
            try? "gitdir: \(repo.appendingPathComponent(".git").path)\n".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
            let wtFound = GitStatusEngine.findRepoRoot(for: wt)
            let wtHead = wtFound.flatMap { GitStatusEngine.readHeadBranch(gitDir: $0.gitDir) }
            check("Git 状态：支持 worktree / submodule 形式的 .git 文件探测与分支读取",
                  wtFound != nil && wtHead?.branch == "main",
                  "wtBranch=\(wtHead?.branch ?? "nil")")

            // 降级快照（大仓库超时保护）：degraded == true 且保留分支名，不输出文件徽章
            if let f = found, let deg = GitStatusEngine.degradedInfo(repoRoot: f.root, gitDir: f.gitDir) {
                check("Git 状态：超时降级模式仅保留分支名且屏蔽文件状态徽章",
                      deg.degraded && deg.branch == "main" && deg.state(for: tracked, isDir: false) == nil)
            } else {
                check("Git 状态：超时降级模式仅保留分支名且屏蔽文件状态徽章", false, "degradedInfo 返回 nil")
            }

            // 开关控制：关闭 showGitStatus 后清除 TabChrome.gitInfo
            let prevGitSetting = app.showGitStatus
            app.showGitStatus = true
            let gitTab = TabModel(path: repo, app: app, mode: .list)
            gitTab.refreshGitStatus(immediate: true)
            _ = waitUntil(2.0, { gitTab.chrome.gitInfo?.branch == "main" })
            let gotBeforeOff = gitTab.chrome.gitInfo?.branch == "main"
            app.showGitStatus = false
            _ = waitUntil(1.0, { gitTab.chrome.gitInfo == nil })
            check("Git 状态：关闭开关后立即清空当前标签页 Git 状态", gotBeforeOff && gitTab.chrome.gitInfo == nil)
            app.showGitStatus = prevGitSetting
        } else {
            check("Git 状态：临时仓库初始化", false, "git init 失败")
        }

        try? fm.removeItem(at: V10)

        // ===== v1.1.0 自测：纯本地文件内容搜索、⌘E 最近访问文件夹快跳、Git 仅看已修改文件过滤 =====
        let V11 = root.appendingPathComponent("v11")
        try? fm.removeItem(at: V11)
        try? fm.createDirectory(at: V11, withIntermediateDirectories: true)

        // 1) 内容搜索：命中源码/文档，自动跳过 node_modules / .git / 二进制文件（扩展名与 NUL 字节检测）
        let srcDir = V11.appendingPathComponent("src")
        let nmDir11 = V11.appendingPathComponent("node_modules/pkg")
        let gitDir11 = V11.appendingPathComponent(".git")
        for d in [srcDir, nmDir11, gitDir11] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let fSwift = srcDir.appendingPathComponent("App.swift")
        let fMd = srcDir.appendingPathComponent("笔记.md")
        let fBin = srcDir.appendingPathComponent("blob.dat")
        let fNm = nmDir11.appendingPathComponent("index.js")
        let fGit = gitDir11.appendingPathComponent("config")
        try? "let tokenValue = \"FileButlerMagic\"\n// second line tokenValue\n".write(to: fSwift, atomically: true, encoding: .utf8)
        try? "这是一份关于 文件管家 的中文说明\n包含 FileButlerMagic 关键字\n".write(to: fMd, atomically: true, encoding: .utf8)
        var binData = Data("FileButlerMagic".utf8); binData.append(0); binData.append(contentsOf: "binary".utf8)
        try? binData.write(to: fBin)
        try? "const x = 'FileButlerMagic';\n".write(to: fNm, atomically: true, encoding: .utf8)
        try? "FileButlerMagic\n".write(to: fGit, atomically: true, encoding: .utf8)

        var hits1: [ContentSearchHit] = []
        let stats1 = ContentSearchEngine.search(root: V11, query: "FileButlerMagic", options: ContentSearchOptions(), token: CancelToken()) { batch, _ in
            hits1.append(contentsOf: batch)
        }
        let hitNames1 = Set(hits1.map { $0.url.lastPathComponent })
        check("文件内容搜索：准确命中文本文件并跳过 node_modules、.git 与含 NUL 的二进制文件",
              hitNames1 == ["App.swift", "笔记.md"] && stats1.matchedFiles == 2 && stats1.skippedBinaryOrLarge >= 1,
              "hits=\(hitNames1.sorted()) skipped=\(stats1.skippedBinaryOrLarge)")

        // 2) 内容搜索：区分大小写、全词匹配、扩展名过滤与中文正文检索
        var optCase = ContentSearchOptions()
        optCase.caseSensitive = true; optCase.wholeWord = true; optCase.extensionsFilter = "swift"
        var hitsCase: [ContentSearchHit] = []
        _ = ContentSearchEngine.search(root: V11, query: "tokenValue", options: optCase, token: CancelToken()) { batch, _ in
            hitsCase.append(contentsOf: batch)
        }
        var hitsCaseMiss: [ContentSearchHit] = []
        _ = ContentSearchEngine.search(root: V11, query: "token", options: optCase, token: CancelToken()) { batch, _ in
            hitsCaseMiss.append(contentsOf: batch)
        }
        var hitsCN: [ContentSearchHit] = []
        _ = ContentSearchEngine.search(root: V11, query: "文件管家", options: ContentSearchOptions(), token: CancelToken()) { batch, _ in
            hitsCN.append(contentsOf: batch)
        }
        check("文件内容搜索：区分大小写、全词匹配、扩展名过滤与中文正文检索",
              hitsCase.count == 1 && hitsCase[0].totalHitsInFile == 2 && hitsCaseMiss.isEmpty &&
              hitsCN.count == 1 && hitsCN[0].url.lastPathComponent == "笔记.md",
              "case=\(hitsCase.count) miss=\(hitsCaseMiss.count) cn=\(hitsCN.count)")

        // 3) 内容搜索：CancelToken 取消后立即中止不返回结果
        let abortedTok = CancelToken()
        abortedTok.cancel()
        var abortedHits: [ContentSearchHit] = []
        let abortedStats = ContentSearchEngine.search(root: V11, query: "FileButlerMagic", options: ContentSearchOptions(), token: abortedTok) { batch, _ in
            abortedHits.append(contentsOf: batch)
        }
        check("文件内容搜索：取消令牌生效后立即停止扫描不返回结果",
              abortedHits.isEmpty && abortedStats.scannedFiles == 0)

        // 4) 最近访问文件夹快跳（⌘E）：30 条上限 + 合并置顶/收藏去重 + 拼音首字母直达
        let prevRecents = app.recents
        let rDirA = V11.appendingPathComponent("视频剪辑工程")
        let rDirB = V11.appendingPathComponent("财务报销归档")
        for d in [rDirA, rDirB] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        app.recents = []
        app.visited(rDirA)
        app.visited(rDirB)
        let rfSnap = PaletteEngine.recentFoldersSnapshot(app)
        let rfRanked = PaletteEngine.rankRecentFolders("spjj", folders: rfSnap, app: app)
        check("最近访问文件夹快跳（⌘E）：聚合最近目录并支持中文拼音首字母直达",
              rfSnap.contains(where: { samePath($0.url, rDirB) }) &&
              rfRanked.first?.title == "视频剪辑工程",
              "top=\(rfRanked.first?.title ?? "nil")")
        app.recents = prevRecents

        // 5) Git 状态一键过滤「只看当前目录已修改文件」与自动恢复
        let fClean = srcDir.appendingPathComponent("Clean.swift")
        let fMod = srcDir.appendingPathComponent("Dirty.swift")
        try? "clean".write(to: fClean, atomically: true, encoding: .utf8)
        try? "dirty".write(to: fMod, atomically: true, encoding: .utf8)
        let filterTab = TabModel(path: srcDir, app: app, mode: .list)
        filterTab.items = [makeItem(fClean), makeItem(fMod)]
        filterTab.chrome.gitInfo = GitRepoInfo(
            repoRoot: V11, resolvedRootPath: V11.resolvingSymlinksInPath().path,
            branch: "main", detached: false, degraded: false, ahead: 0, behind: 0,
            stagedCount: 0, modifiedCount: 1, untrackedCount: 0, conflictCount: 0,
            fileStates: ["src/Dirty.swift": .modified], dirtyDirs: ["src"]
        )
        filterTab.gitModifiedOnly = true
        let filteredNames = filterTab.display.map { $0.name }
        filterTab.gitModifiedOnly = false
        let restoredNames = Set(filterTab.display.map { $0.name })
        check("Git 状态过滤：开启「仅看当前目录已修改文件」只保留变更项，关闭后恢复全部列表",
              filteredNames == ["Dirty.swift"] && restoredNames == ["Clean.swift", "Dirty.swift"],
              "filtered=\(filteredNames) restored=\(restoredNames.sorted())")

        try? fm.removeItem(at: V11)

        // ===== v1.2.0 自测：原生网络卷连接管理（SMB / WebDAV）+ 预览式本地智能整理规则（全可撤销） =====
        let V12 = root.appendingPathComponent("v12")
        try? fm.removeItem(at: V12)
        try? fm.createDirectory(at: V12, withIntermediateDirectories: true)

        // 1) 网络卷 URL 构造：SMB / WebDAV HTTPS / 自定义端口 / 剥离重复协议头
        let smbSrv = NetworkServer(name: "家里 NAS", proto: .smb, host: "smb://192.168.1.8", port: nil, sharePath: "media/raw", username: "yost", savePassword: false)
        let davSrv = NetworkServer(name: "本地 WebDAV", proto: .webdavHTTPS, host: "webdav.local", port: 8443, sharePath: "/dav/docs", username: "tester", savePassword: false)
        check("网络卷管理：SMB 与 WebDAV URL 构造及重复协议头清理",
              smbSrv.buildURL(includeUsername: true)?.absoluteString == "smb://yost@192.168.1.8/media/raw" &&
              smbSrv.displayAddress == "smb://192.168.1.8/media/raw" &&
              davSrv.buildURL(includeUsername: false)?.absoluteString == "https://webdav.local:8443/dav/docs",
              "smb=\(smbSrv.displayAddress) dav=\(davSrv.displayAddress)")

        // 2) 网络服务器收藏持久化与已挂载卷匹配
        let prevServers = app.networkServers
        let mockSrv = NetworkServer(name: "测试共享", proto: .smb, host: "nas.local", port: nil, sharePath: "Clips", username: "", savePassword: false, lastMountPath: "/Volumes/Clips")
        app.saveNetworkServer(mockSrv, password: nil)
        let mockVol = VolumeInfo(url: URL(fileURLWithPath: "/Volumes/Clips"), name: "Clips", free: 100 << 30, total: 500 << 30, isExternal: true, isEjectable: true)
        let matched = app.networkServers.first(where: { $0.id == mockSrv.id })?.matchedVolume(in: [mockVol])
        app.removeNetworkServer(mockSrv)
        check("网络卷管理：服务器收藏增删持久化与已挂载卷路径匹配",
              matched?.name == "Clips" && !app.networkServers.contains(where: { $0.id == mockSrv.id }))
        app.networkServers = prevServers
        Settings.networkServers = prevServers

        // 3) 智能整理预览：下载整理 + 相机素材分类 + 跳过已有子文件夹 + 同名冲突自动避重
        let orgDir = V12.appendingPathComponent("DownloadsMock")
        let existingSub = orgDir.appendingPathComponent("已有项目")
        let preImgDir = orgDir.appendingPathComponent("图片与截图")
        try? fm.createDirectory(at: existingSub, withIntermediateDirectories: true)
        try? fm.createDirectory(at: preImgDir, withIntermediateDirectories: true)
        let oDmg = orgDir.appendingPathComponent("App.dmg")
        let oZip = orgDir.appendingPathComponent("archive.zip")
        let oPdf = orgDir.appendingPathComponent("合同.pdf")
        let oPng = orgDir.appendingPathComponent("shot.png")
        let oConflict = preImgDir.appendingPathComponent("shot.png")
        let oLrf = orgDir.appendingPathComponent("DJI_0001.LRF")
        for u in [oDmg, oZip, oPdf, oPng, oConflict, oLrf] {
            try? "payload-\(u.lastPathComponent)".write(to: u, atomically: true, encoding: .utf8)
        }
        let dlPlan = SmartOrganizeEngine.plan(in: orgDir, options: OrganizeOptions(rule: .downloadsCleanup))
        let dlMap = Dictionary(uniqueKeysWithValues: dlPlan.map { ($0.fileName, $0) })
        let mediaPlan = SmartOrganizeEngine.plan(in: orgDir, options: OrganizeOptions(rule: .mediaCreator))
        let mediaMap = Dictionary(uniqueKeysWithValues: mediaPlan.map { ($0.fileName, $0) })
        check("智能整理预览：准确分类下载/相机素材，保留子文件夹并自动避让目标重名",
              dlPlan.count == 5 &&
              dlMap["App.dmg"]?.category == "安装包" &&
              dlMap["archive.zip"]?.category == "压缩包" &&
              dlMap["合同.pdf"]?.category == "文稿与表格" &&
              dlMap["shot.png"]?.renamedForConflict == true &&
              dlMap["shot.png"]?.targetURL.lastPathComponent == "shot 2.png" &&
              mediaMap["DJI_0001.LRF"]?.category == "代理与字幕" &&
              !dlPlan.contains(where: { $0.fileName == "已有项目" }),
              "dl=\(dlPlan.map { "\($0.fileName)->\($0.category)/\($0.targetURL.lastPathComponent)" })")

        // 4) 智能整理时间过滤（minAgeDays）与按年月归档
        let oldDate = Date(timeIntervalSinceNow: -20 * 86400)
        try? fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oPdf.path)
        let agePlan = SmartOrganizeEngine.plan(in: orgDir, options: OrganizeOptions(rule: .byYearMonth, minAgeDays: 10))
        check("智能整理预览：按修改时间天数阈值筛选并生成 YYYY-MM 目标文件夹",
              agePlan.count == 1 && agePlan[0].fileName == "合同.pdf" && agePlan[0].category.count == 7 && agePlan[0].category.contains("-"),
              "agePlan=\(agePlan.map { "\($0.fileName)->\($0.category)" })")

        // 5) 智能整理执行 + 单步撤销完整还原
        let execOrg = SmartOrganizeEngine.execute(dlPlan)
        let movedOK = execOrg.errors.isEmpty && execOrg.movedCount == 5 &&
            fm.fileExists(atPath: orgDir.appendingPathComponent("安装包/App.dmg").path) &&
            fm.fileExists(atPath: orgDir.appendingPathComponent("图片与截图/shot 2.png").path) &&
            !fm.fileExists(atPath: oDmg.path)
        var orgUndoneOK = false
        if let uop = execOrg.undoOp, let inv = try? FileOps.undoWithInverse(uop) {
            orgUndoneOK = fm.fileExists(atPath: oDmg.path) &&
                fm.fileExists(atPath: oPng.path) &&
                fm.fileExists(atPath: oConflict.path) &&
                !fm.fileExists(atPath: orgDir.appendingPathComponent("安装包").path)
            for t in inv.trashed where t.path.contains("/.Trash") { try? fm.removeItem(at: t) }
        }
        check("智能整理执行与撤销：一键归档全部选中文件，单步撤销无损还原且清理新建空目录",
              movedOK && orgUndoneOK,
              "moved=\(execOrg.movedCount) movedOK=\(movedOK) undoneOK=\(orgUndoneOK) errs=\(execOrg.errors)")

        try? fm.removeItem(at: V12)

        // ===== v1.3.0 自测：文件夹空格预览计算真实大小与项目数 + Raycast 居中搜索框与搜索结果保存 =====
        let V13 = root.appendingPathComponent("v13")
        try? fm.removeItem(at: V13)
        let peekDir = V13.appendingPathComponent("PeekFolder")
        let peekSub = peekDir.appendingPathComponent("sub")
        try? fm.createDirectory(at: peekSub, withIntermediateDirectories: true)
        let pFileA = peekDir.appendingPathComponent("alpha_report.txt")
        let pFileB = peekSub.appendingPathComponent("nested_budget.md")
        try? Data(repeating: 0x41, count: 16_384).write(to: pFileA)
        try? "FileButlerV13Magic预算报告".write(to: pFileB, atomically: true, encoding: .utf8)

        // 1) FolderPeek 真实大小计算 + CancelToken 立即中止
        let peekCalc = FolderPeek.calculateSize(peekDir, modified: nil, token: CancelToken())
        let peekCancelTok = CancelToken(); peekCancelTok.cancel()
        let peekAborted = FolderPeek.calculateSize(peekDir, modified: nil, token: peekCancelTok)
        check("文件夹空格预览：递归计算文件夹真实占用大小并支持 CancelToken 立即取消",
              !peekCalc.cancelled && peekCalc.bytes >= 16_384 &&
              FolderPeek.formatFolderBytes(0, capped: false) == "0 字节" &&
              FolderPeek.formatFolderBytes(peekCalc.bytes, capped: false).contains("KB") &&
              peekAborted.cancelled,
              "bytes=\(peekCalc.bytes) fmt=\(FolderPeek.formatFolderBytes(peekCalc.bytes, capped: false))")

        // 2) Raycast 居中搜索框：文件名递归搜索、保存结果快照、持久化、在主列表打开与 Markdown 导出
        let prevSavedResults = app.savedSearchResults
        app.savedSearchResults = []; Settings.savedSearchResults = []
        app.active = 0
        app.activeTab.navigate(V13)
        _ = waitUntil(1.5, { app.activeTab.items.contains(where: { $0.name == "PeekFolder" }) })

        let sm = app.searchModal
        sm.open()
        sm.setScope(.subfolders)
        sm.setMatchMode(.name)
        sm.setQuery("nested")
        let foundNested = waitUntil(2.0, { sm.results.contains(where: { $0.name == "nested_budget.md" }) }) != nil
        let savedSnap = sm.commitSaveSnapshot(customName: "v13预算结果")
        let persistedOK = savedSnap != nil &&
            app.savedSearchResults.contains(where: { $0.name == "v13预算结果" && $0.count == 1 }) &&
            Settings.savedSearchResults.contains(where: { $0.name == "v13预算结果" })
        let mdExport = savedSnap?.exportMarkdown() ?? ""
        check("居中搜索框与结果保存：子文件夹搜索命中、保存结果快照持久化并生成 Markdown 清单",
              foundNested && persistedOK && mdExport.contains("# 搜索结果：v13预算结果") && mdExport.contains("nested_budget.md"),
              "found=\(foundNested) saved=\(savedSnap?.count ?? 0)")

        // 3) 在居中搜索框内回顾已存结果 + 在主列表 Tab 中打开已存结果快照 + 重命名与删除
        var modalRecallOK = false
        var tabRecallOK = false
        if let sr = savedSnap {
            sm.openSavedInsideModal(sr)
            modalRecallOK = sm.viewingSaved?.id == sr.id && sm.results.map { $0.name } == ["nested_budget.md"]
            sm.close(refocus: false)
            app.openSavedSearchResult(sr)
            tabRecallOK = app.activeTab.savedResult?.id == sr.id &&
                app.activeTab.display.map { $0.name } == ["nested_budget.md"] &&
                app.activeTab.title == "v13预算结果"
            app.activeTab.clearSearch()
            app.renameSavedSearchResult(sr, to: "预算清单重命名")
            let renamedOK = app.savedSearchResults.first(where: { $0.id == sr.id })?.name == "预算清单重命名"
            app.removeSavedSearchResult(sr)
            let removedOK = !app.savedSearchResults.contains(where: { $0.id == sr.id })
            check("已存搜索结果复用与管理：支持搜索框内回顾、主列表打开、重命名与删除",
                  modalRecallOK && tabRecallOK && renamedOK && removedOK,
                  "modal=\(modalRecallOK) tab=\(tabRecallOK) rename=\(renamedOK) remove=\(removedOK)")
        } else {
            check("已存搜索结果复用与管理：支持搜索框内回顾、主列表打开、重命名与删除", false, "savedSnap 为空")
        }

        // 4) 居中搜索框：内容模式流式检索命中文本内容
        sm.open()
        sm.setScope(.subfolders)
        sm.setMatchMode(.contents)
        sm.setQuery("FileButlerV13Magic")
        let contentFound = waitUntil(2.0, { sm.results.contains(where: { $0.name == "nested_budget.md" }) }) != nil
        let hasSnippet = sm.contentSnippets[pFileB.standardizedFileURL.path]?.contains("FileButlerV13Magic") == true
        sm.close(refocus: false)
        check("居中搜索框：切换「内容」模式可流式搜索正文并附带命中行预览",
              contentFound && hasSnippet,
              "found=\(contentFound) snip=\(sm.contentSnippets[pFileB.standardizedFileURL.path] ?? "nil")")

        // 5) v1.3.1：默认搜索范围为整台 Mac + 相关性打分（精准/用户目录高于缓存/node_modules）
        let freshModal = SearchModalModel()
        let homeP = fm.homeDirectoryForCurrentUser.path
        let userHit = FileItem(url: URL(fileURLWithPath: homeP + "/Desktop/report.pdf"), name: "report.pdf", isDir: false, isPackage: false, size: 1024, modified: now, created: now, kind: "PDF", hidden: false, tags: [])
        let cacheHit = FileItem(url: URL(fileURLWithPath: homeP + "/Library/Caches/com.foo/report_backup.pdf"), name: "report_backup.pdf", isDir: false, isPackage: false, size: 1024, modified: now.addingTimeInterval(-90 * 86400), created: now, kind: "PDF", hidden: false, tags: [])
        let sUser = SearchModalModel.relevanceScore(item: userHit, query: "report", currentRootPath: homeP + "/Downloads", homePath: homeP, now: now)
        let sCache = SearchModalModel.relevanceScore(item: cacheHit, query: "report", currentRootPath: homeP + "/Downloads", homePath: homeP, now: now)
        check("居中搜索框（v1.3.1）：默认范围为整台 Mac，且用户目录精准命中显著高于系统缓存路径",
              freshModal.scope == .mac && sUser > sCache + 500,
              "defaultScope=\(freshModal.scope.rawValue) sUser=\(sUser) sCache=\(sCache)")

        app.savedSearchResults = prevSavedResults
        Settings.savedSearchResults = prevSavedResults
        try? fm.removeItem(at: V13)
    }
}
