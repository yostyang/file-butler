import AppKit
import ImageIO
import UniformTypeIdentifiers

/// v0.8 界面测试：预览栏里看代码着色和 Markdown（可切回编辑并写回文件），以及图片处理表单。
/// 亮色、暗色都截图。截图先只保存，等人工看过再用 ./test.sh --approve 收进基准图。
extension UITestRunner {
    func findView(_ id: String) -> NSView? {
        func walk(_ v: NSView) -> NSView? {
            if v.accessibilityIdentifier() == id { return v }
            for s in v.subviews { if let f = walk(s) { return f } }
            return nil
        }
        if let root = win.contentView, let f = walk(root) { return f }
        if let sheet = win.attachedSheet?.contentView, let f = walk(sheet) { return f }
        return nil
    }
    func textView(_ id: String) -> NSTextView? { findView(id) as? NSTextView }
    func previewCrop() -> NSRect {
        let pr = paneRect(0)
        let full = win.contentView!.superview!
        return NSRect(x: pr.maxX + 1, y: 30, width: max(20, full.bounds.width - pr.maxX - 1), height: max(20, full.bounds.height - 70))
    }
    func appearance(_ name: NSAppearance.Name) {
        let ap = NSAppearance(named: name)
        NSApp.appearance = ap
        win.appearance = ap
    }
    func png(_ url: URL, _ w: Int, _ h: Int) {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.setFillColor(CGColor(red: 0.85, green: 0.2, blue: 0.15, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(red: 0.95, green: 0.85, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 4, y: 4, width: w / 2, height: h / 2))
        guard let img = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
    func shotBytes(_ name: String) -> Int { (try? fm.attributesOfItem(atPath: TestEnv.out.appendingPathComponent(name + ".png").path)[.size] as? Int) ?? 0 }

    func v08Tests() async {
        let F = TestEnv.fixture.realFileURL
        let D = F.appendingPathComponent("v08")
        try? fm.removeItem(at: D)
        try? fm.createDirectory(at: D, withIntermediateDirectories: true)
        let code = """
        func greet() {
            let name = "butler"
            return 1
        }
        """
        mkfile(D.appendingPathComponent("greet.swift"), code)
        mkfile(D.appendingPathComponent("笔记.md"), "# 标题\n\n这是一段正文。\n")
        png(D.appendingPathComponent("red.png"), 40, 20)
        // 和 TestEnv.makeFixture 一样钉在 2026-01-01。否则预览信息里的创建/修改时间是当前时钟，
        // 批准基准图和随后对比差一分钟就会让语法/Markdown 截图失败。
        let fixed = Date(timeIntervalSince1970: 1767225600)
        for u in [D, D.appendingPathComponent("greet.swift"), D.appendingPathComponent("笔记.md"), D.appendingPathComponent("red.png")] {
            try? fm.setAttributes([.creationDate: fixed, .modificationDate: fixed], ofItemAtPath: u.path)
        }
        let original = (try? Data(contentsOf: D.appendingPathComponent("red.png"))) ?? Data()
        appearance(.aqua)
        app.dual = false
        app.showPreview = true
        app.shelf.visible = false
        await go(0, D, .list)
        await clickPane(0)
        pinPreviewWidth(300)
        await settle(0.4)

        await tableSelect(0, ["greet.swift"])
        var ms = await waitUntil(4) { (self.textView("code-preview")?.string.contains("func") ?? false) && (self.textView("code-preview")?.string.contains("butler") ?? false) }
        let codeView = textView("code-preview")
        check("预览：选中 Swift 文件后显示着色文本，且不能直接改",
              codeView?.string.contains("func") == true && codeView?.string.contains("butler") == true && codeView?.isEditable == false,
              "\(ms)ms \(codeView?.string.prefix(40) ?? "")")
        let crop = previewCrop()
        shot("ui-v08-syntax-light", crop: crop)
        appearance(.darkAqua)
        await settle(0.5)
        shot("ui-v08-syntax-dark", crop: previewCrop())
        appearance(.aqua)
        await settle(0.3)
        check("预览：代码着色的亮色 / 暗色截图", shotBytes("ui-v08-syntax-light") > 2000 && shotBytes("ui-v08-syntax-dark") > 2000)

        await tableSelect(0, ["笔记.md"])
        ms = await waitUntil(4) {
            guard let s = self.textView("md-preview")?.string else { return false }
            return s.contains("标题") && !s.contains("# 标题")
        }
        let preview = textView("md-preview")
        let mode = findView("md-mode") as? NSSegmentedControl
        check("预览：Markdown 先显示排版，标题不再带着 #",
              preview?.string.contains("标题") == true && preview?.string.contains("# 标题") != true && mode?.label(forSegment: 0) == FBString.t("预览", "Preview") && mode?.label(forSegment: 1) == FBString.t("编辑", "Edit"),
              "\(ms)ms \(preview?.string.prefix(40) ?? "") labels=\(mode?.label(forSegment: 0) ?? "")/\(mode?.label(forSegment: 1) ?? "")")
        shot("ui-v08-markdown-light", crop: previewCrop())
        appearance(.darkAqua); await settle(0.5)
        shot("ui-v08-markdown-dark", crop: previewCrop())
        appearance(.aqua); await settle(0.3)

        mode?.selectedSegment = 1
        mode?.sendAction(mode?.action, to: mode?.target)
        ms = await waitUntil(3) { self.textView("md-editor") != nil }
        let editor = textView("md-editor")
        check("预览：切到编辑后可以改这个 Markdown 文件", editor?.isEditable == true && editor?.string.contains("# 标题") == true, "\(ms)ms")
        if let editor {
            win.makeFirstResponder(editor)
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        }
        shot("ui-v08-markdown-edit-light", crop: previewCrop())
        appearance(.darkAqua); await settle(0.4)
        shot("ui-v08-markdown-edit-dark", crop: previewCrop())
        appearance(.aqua); await settle(0.2)
        type("\n补了一句。")
        let back = findView("md-mode") as? NSSegmentedControl
        back?.selectedSegment = 0
        back?.sendAction(back?.action, to: back?.target)
        let note = D.appendingPathComponent("笔记.md")
        ms = await waitUntil(4) {
            ((try? String(contentsOf: note, encoding: .utf8)) ?? "").contains("补了一句。") && (self.textView("md-preview")?.string.contains("补了一句") ?? false)
        }
        check("预览：切回预览会写入文件，并重新排版",
              ((try? String(contentsOf: note, encoding: .utf8)) ?? "").contains("补了一句。") && textView("md-preview")?.string.contains("补了一句") == true,
              "\(ms)ms")
        check("预览：Markdown 亮色 / 暗色截图（排版和编辑）",
              ["ui-v08-markdown-light", "ui-v08-markdown-dark", "ui-v08-markdown-edit-light", "ui-v08-markdown-edit-dark"].allSatisfy { shotBytes($0) > 2000 })
        app.undo()
        _ = await waitUntil(6) { self.idle() && !((try? String(contentsOf: note, encoding: .utf8)) ?? "").contains("补了一句。") }
        check("预览：撤销 Markdown 编辑后文件回到保存前", !((try? String(contentsOf: note, encoding: .utf8)) ?? "").contains("补了一句。"))
        for u in app.lastUndoTrashed where u.path.contains("/.Trash") { try? fm.removeItem(at: u) }

        await tableSelect(0, ["red.png"])
        if let p = rowPoint(0, "red.png") {
            let menuTitle = imageBatchTitle(1)
            let titles = await rightClickMenu(p, choose: menuTitle)
            ms = await waitUntil(3) { self.win.attachedSheet != nil }
            let keep = findView("ib-keep") as? NSButton
            check("图片处理：右键打开表单，默认勾选保留原件",
                  titles.contains(menuTitle) && win.attachedSheet != nil && keep?.state == .on,
                  "\(ms)ms \(titles.suffix(4).joined(separator: " | ")) keep=\(keep?.state == .on)")
            if let format = findView("ib-format") as? NSPopUpButton { format.selectItem(at: 1); format.sendAction(format.action, to: format.target) }
            if let resize = findView("ib-resize") as? NSPopUpButton { resize.selectItem(at: 1); resize.sendAction(resize.action, to: resize.target) }
            // 选「按百分比」时空字段会先判为无效。必须像打字一样写入，controlTextDidChange 才会重新校验并点亮「处理」。
            let typed = await typeSheetField(findView("ib-percent") as? NSTextField, "50")
            let hint = (findView("ib-hint") as? NSTextField)?.stringValue ?? ""
            let ready = (findView("ib-ok") as? NSButton)?.isEnabled == true && !hint.contains("1 到 800")
            check("图片处理：像打字一样填入 50 后可以处理", typed && ready, "typed=\(typed) hint=\(hint)")
            await shotPanel("ui-v08-image-light", .aqua)
            await shotPanel("ui-v08-image-dark", .darkAqua)
            appearance(.aqua)
            check("图片处理：表单的亮色 / 暗色截图", shotBytes("ui-v08-image-light") > 2000 && shotBytes("ui-v08-image-dark") > 2000)
            (findView("ib-ok") as? NSButton)?.performClick(nil)
            let jpeg = D.appendingPathComponent("red.jpg")
            let pngURL = D.appendingPathComponent("red.png")
            ms = await waitUntil(8) { self.idle() && self.exists(jpeg) }
            check("图片处理：生成 red.jpg，原 PNG 保持原样",
                  exists(jpeg) && exists(pngURL) && (try? Data(contentsOf: pngURL)) == original && ImageBatch.dimensions(jpeg).map { $0 == 20 && $1 == 10 } == true,
                  "\(ms)ms \(ImageBatch.dimensions(jpeg).map { "\($0)x\($1)" } ?? "nil")")
            app.undo()
            ms = await waitUntil(8) { self.idle() && !self.exists(jpeg) && self.exists(pngURL) }
            check("图片处理：撤销后新文件消失，原图还在", !exists(jpeg) && exists(pngURL) && (try? Data(contentsOf: pngURL)) == original, "\(ms)ms")
            for u in app.lastUndoTrashed where u.path.contains("/.Trash") { try? fm.removeItem(at: u) }
            app.closeImageBatch()
        } else {
            check("图片处理：找到 red.png 这一行", false)
        }
        appearance(.aqua)
        app.showPreview = false
        try? fm.removeItem(at: D)
        await go(0, F, .list)
        await settle(0.3)
    }

    /// 在表单的文本框里打字。直接改 stringValue 不会走 controlTextDidChange，校验不会更新。
    @discardableResult func typeSheetField(_ field: NSTextField?, _ text: String) async -> Bool {
        guard let field, field.window != nil else { return false }
        // selectText 和点进输入框一样：装上字段编辑器并成为第一响应者，随后 insertText 才会通知 delegate。
        field.selectText(nil)
        await settle(0.15)
        guard let editor = field.currentEditor() as? NSTextView else { return false }
        let all = NSRange(location: 0, length: (editor.string as NSString).length)
        editor.insertText(text, replacementRange: all)
        return field.stringValue == text
    }
    func shotPanel(_ name: String, _ appearanceName: NSAppearance.Name) async {
        guard let sh = win.attachedSheet, let v = sh.contentView else { return }
        let ap = NSAppearance(named: appearanceName)
        sh.appearance = ap
        v.appearance = ap
        appearance(appearanceName)
        await settle(0.35)
        v.layoutSubtreeIfNeeded()
        // 内容视图本身不铺底色，直接截它会得到透明底。垫一层窗口背景色，cacheDisplay 才会带上不透明的面板。
        let bg = SheetBackdrop(frame: v.bounds)
        bg.appearance = ap
        bg.autoresizingMask = [.width, .height]
        v.addSubview(bg, positioned: .below, relativeTo: v.subviews.first)
        defer { bg.removeFromSuperview() }
        sh.displayIfNeeded()
        shot(name, view: v)
    }
}

/// 截图用的不透明底。只在测试里垫到表单内容后面，不改变正式界面。
final class SheetBackdrop: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}
