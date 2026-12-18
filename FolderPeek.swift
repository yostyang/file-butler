import AppKit

/// 文件夹的快速查看（参考默认访达：选中文件夹按空格，左右两栏布局，左侧大文件夹图标，右侧展示名称、真实大小与项目数、修改时间，并提供「空间分析…」快捷入口）。
/// 不激活、不抢焦点：空格 / Esc / 方向键仍由文件列表处理。
/// 打开后在后台异步计算一级项目数与递归总大小，关闭或切换选中项时通过 CancelToken 立即取消，空闲零轮询。
final class FolderPeek: NSObject, NSWindowDelegate {
    static let shared = FolderPeek()
    private var panel: NSPanel?
    private(set) var url: URL?
    private weak var app: AppState?
    private var gen = 0
    private var sizeToken: CancelToken?

    let icon = NSImageView()
    let name = NSTextField(labelWithString: "")
    let size = NSTextField(labelWithString: "")
    private let sep = NSTextField(labelWithString: "，")
    let count = NSTextField(labelWithString: "")
    let date = NSTextField(labelWithString: "")
    let button = NSButton(title: "空间分析…", target: nil, action: nil)
    private let metaRow = NSStackView()

    var isVisible: Bool { panel?.isVisible == true && url != nil }

    /// 后台递归计算文件夹总大小（优先命中 FolderSizeCache；带数量/时间上限与 CancelToken 立即取消）
    static func calculateSize(_ root: URL, modified: Date?, token: CancelToken,
                              maxVisit: Int = 200_000, deadline: TimeInterval = 5.0) -> (bytes: Int64, capped: Bool, cancelled: Bool) {
        if token.isCancelled { return (0, false, true) }
        if let cached = FolderSizeCache.lookup(root, modified: modified), !cached.capped {
            return (cached.bytes, false, false)
        }
        return FolderSizeCache.computeSync(root, maxVisit: maxVisit, deadline: deadline, isCancelled: { token.isCancelled })
    }

    static func formatFolderBytes(_ bytes: Int64, capped: Bool) -> String {
        let base = bytes <= 0 ? "0 字节" : fmtBytes(bytes)
        return capped ? "≥ \(base)" : base
    }

    func show(_ u: URL, app: AppState) {
        self.app = app
        let p = panel ?? makePanel()
        sizeToken?.cancel()
        let tok = CancelToken()
        sizeToken = tok
        url = u; gen += 1; let g = gen
        let it = makeItem(u)
        p.title = it.name
        icon.image = ThumbCache.icon(u)
        name.stringValue = it.name
        count.stringValue = "正在计算项目数…"
        date.stringValue = "修改时间：" + finderDate(it.modified)

        // 若缓存里已有新鲜且未截断的大小，立即展示
        let cached = FolderSizeCache.lookup(u, modified: it.modified)
        if let c = cached, !c.capped {
            size.stringValue = Self.formatFolderBytes(c.bytes, capped: false)
        } else {
            size.stringValue = "正在计算大小…"
        }
        sep.isHidden = false

        let hidden = app.showHidden
        let mod = it.modified

        // 1) 一级项目数（极快，通常 < 2ms）
        DispatchQueue.global(qos: .userInitiated).async {
            if tok.isCancelled { return }
            let n = (try? FileManager.default.contentsOfDirectory(
                at: u,
                includingPropertiesForKeys: nil,
                options: hidden ? [] : [.skipsHiddenFiles]
            ))?.count
            DispatchQueue.main.async {
                guard g == self.gen, !tok.isCancelled else { return }
                if let n = n {
                    self.count.stringValue = "\(n) 个项目"
                    if n == 0 {
                        // 空文件夹无需递归统计大小
                        self.size.stringValue = "0 字节"
                        tok.cancel()
                    }
                } else {
                    self.count.stringValue = "无法读取内容"
                }
            }
        }

        // 2) 递归计算文件夹实际占用大小（未命中新鲜缓存时启动，带 CancelToken 随时中止）
        if cached == nil || cached?.capped == true {
            DispatchQueue.global(qos: .utility).async {
                let res = Self.calculateSize(u, modified: mod, token: tok)
                if res.cancelled || tok.isCancelled { return }
                DispatchQueue.main.async {
                    guard g == self.gen, !tok.isCancelled else { return }
                    self.size.stringValue = Self.formatFolderBytes(res.bytes, capped: res.capped)
                }
            }
        }

        if !p.isVisible { place(p) }
        p.orderFront(nil)
    }

    func close() {
        sizeToken?.cancel(); sizeToken = nil
        gen += 1; url = nil
        panel?.orderOut(nil)
    }

    @objc func analyze() {
        guard let u = url, let app = app else { return }
        close()
        app.sizeReq = SizeReq(url: u)
    }

    func windowWillClose(_ n: Notification) {
        sizeToken?.cancel(); sizeToken = nil
        gen += 1; url = nil
    }

    private func place(_ p: NSPanel) {
        #if FB_TESTING
        if TestEnv.active { p.setFrameOrigin(NSPoint(x: -6000, y: -6000)); return }
        #endif
        if let w = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.toolbar != nil }) {
            let f = w.frame
            p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.midY - p.frame.height / 2))
        } else { p.center() }
    }

    private func makePanel() -> NSPanel {
        let W: CGFloat = 520, H: CGFloat = 248
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: W, height: H),
                        styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: true)
        p.isFloatingPanel = true; p.becomesKeyOnlyIfNeeded = true; p.hidesOnDeactivate = true
        p.isReleasedWhenClosed = false; p.delegate = self
        p.titlebarAppearsTransparent = true

        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        bg.material = .popover
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.autoresizingMask = [.width, .height]

        let v = FlippedView(frame: NSRect(x: 0, y: 0, width: W, height: H))
        v.autoresizingMask = [.width, .height]

        // 左侧大文件夹图标（对齐默认访达比例）
        icon.frame = NSRect(x: 34, y: (H - 168) / 2, width: 168, height: 168)
        icon.imageScaling = .scaleProportionallyUpOrDown
        v.addSubview(icon)

        // 右侧信息区（左对齐：粗体文件夹名 → 大小，项目数 → 修改时间 → 空间分析按钮）
        let rx: CGFloat = 224
        let rw: CGFloat = W - rx - 28

        name.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        name.textColor = .labelColor
        name.alignment = .left
        name.lineBreakMode = .byTruncatingMiddle
        name.frame = NSRect(x: rx, y: 66, width: rw, height: 26)
        v.addSubview(name)

        for f in [size, sep, count] {
            f.font = NSFont.systemFont(ofSize: 13)
            f.textColor = .secondaryLabelColor
            f.alignment = .left
            f.lineBreakMode = .byTruncatingTail
            f.setContentHuggingPriority(.required, for: .horizontal)
        }
        size.setContentCompressionResistancePriority(.required, for: .horizontal)
        sep.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaRow.orientation = .horizontal
        metaRow.alignment = .firstBaseline
        metaRow.spacing = 0
        metaRow.distribution = .gravityAreas
        metaRow.addArrangedSubview(size)
        metaRow.addArrangedSubview(sep)
        metaRow.addArrangedSubview(count)
        metaRow.frame = NSRect(x: rx, y: 100, width: rw, height: 20)
        v.addSubview(metaRow)

        date.font = NSFont.systemFont(ofSize: 12.5)
        date.textColor = .secondaryLabelColor
        date.alignment = .left
        date.lineBreakMode = .byTruncatingTail
        date.frame = NSRect(x: rx, y: 126, width: rw, height: 19)
        v.addSubview(date)

        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 12)
        button.target = self
        button.action = #selector(analyze)
        button.frame = NSRect(x: rx, y: 160, width: 108, height: 26)
        v.addSubview(button)

        bg.addSubview(v)
        p.contentView = bg
        panel = p
        return p
    }
}
