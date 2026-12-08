import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// v0.8 自测：语法着色、Markdown 排版与存储撤销、批量图片（默认另存、冲突、翻转、缩放、覆盖后撤销）。只在 /tmp/fb-test 里操作。
extension SelfTest {
    static func v08(root: URL, report: (String, Bool, String) -> Void) {
        func check(_ n: String, _ ok: Bool, _ note: String = "") { report(n, ok, note) }
        let fm = FileManager.default
        let dir = root.appendingPathComponent("v08")
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var trash: [URL] = []
        defer {
            for u in trash where u.path.contains("/.Trash/") { try? fm.removeItem(at: u) }
            try? fm.removeItem(at: dir)
        }
        func text(_ u: URL) -> String { (try? String(contentsOf: u, encoding: .utf8)) ?? "" }
        func fg(_ a: NSAttributedString, _ word: String) -> NSColor? {
            let r = (a.string as NSString).range(of: word)
            guard r.location != NSNotFound else { return nil }
            return a.attribute(.foregroundColor, at: r.location, effectiveRange: nil) as? NSColor
        }
        func font(_ a: NSAttributedString, _ word: String) -> NSFont? {
            let r = (a.string as NSString).range(of: word)
            guard r.location != NSNotFound else { return nil }
            return a.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont
        }

        check("文案：中文和英文都有，而且不是同一句",
              FBString.pick("预览", "Preview", english: false) == "预览"
                && FBString.pick("预览", "Preview", english: true) == "Preview")
        check("文案：当前语言取到其中一边",
              FBString.t("处理图片", "Process Images") == FBString.pick("处理图片", "Process Images", english: FBString.english))
        check("图片处理默认保留原件", ImageBatchOptions().keepOriginals)
        check("目标尺寸：50% 与限制长边",
              ImageBatch.targetPixels(width: 40, height: 20, resize: .percent(50)) == (20, 10)
                && ImageBatch.targetPixels(width: 40, height: 20, resize: .maxEdge(10)) == (10, 5)
                && ImageBatch.targetPixels(width: 8, height: 4, resize: .maxEdge(100)) == (8, 4)
                && ImageBatch.targetPixels(width: 40, height: 20, resize: .fit(10, 10)) == (10, 5))
        let jpg = URL(fileURLWithPath: "/tmp/photo.jpg")
        check("输出名：保留原件且格式不变时不占用原名",
              ImageBatch.outputName(source: jpg, format: .keep, keepOriginals: true) == "photo" + FBString.t(" 处理", " processed") + ".jpg")
        check("输出名：转换格式时用新扩展名；不保留原件时可以沿用原名",
              ImageBatch.outputName(source: jpg, format: .png, keepOriginals: true) == "photo.png"
                && ImageBatch.outputName(source: jpg, format: .keep, keepOriginals: false) == "photo.jpg")
        check("选项校验：百分比越界会被拦住", ImageBatch.validate(ImageBatchOptions(resize: .percent(0))) != nil && ImageBatch.validate(ImageBatchOptions()) == nil)

        check("语言：Swift / JSON / YAML / Dockerfile 能识别，普通文本和 Markdown 不进代码着色",
              SyntaxHighlight.language(for: dir.appendingPathComponent("A.swift")) == .swift
                && SyntaxHighlight.language(for: dir.appendingPathComponent("a.json")) == .json
                && SyntaxHighlight.language(for: dir.appendingPathComponent("a.yml")) == .yaml
                && SyntaxHighlight.language(for: dir.appendingPathComponent("Dockerfile")) == .docker
                && SyntaxHighlight.language(for: dir.appendingPathComponent("说明.txt")) == nil
                && SyntaxHighlight.language(for: dir.appendingPathComponent("说明.md")) == nil
                && !MarkdownDoc.isMarkdown(dir.appendingPathComponent("A.swift"))
                && MarkdownDoc.isMarkdown(dir.appendingPathComponent("说明.md")))

        let src = "func greet() {\n    let name = \"butler\" // note\n    return 42\n}\n"
        let colored = SyntaxHighlight.render(SyntaxDocument(text: src, runs: SyntaxHighlight.parse(src, language: .swift), note: ""))
        let cFunc = fg(colored, "func"), cName = fg(colored, "greet"), cStr = fg(colored, "butler"), cNote = fg(colored, "note"), cNum = fg(colored, "42")
        check("语法着色：关键字、字符串、注释、数字颜色各不相同",
              cFunc != nil && cName != nil && cFunc != cName && cStr != cName && cNote != cFunc && cNum != cFunc && cStr != cNote,
              "func=\(cFunc.map { "\($0)" } ?? "nil")")
        let json = SyntaxHighlight.render(SyntaxDocument(text: "{ \"a\": true, \"n\": 1 }\n", runs: SyntaxHighlight.parse("{ \"a\": true, \"n\": 1 }\n", language: .json), note: ""))
        check("语法着色：JSON 的 true 和字符串不是一个颜色", fg(json, "true") != nil && fg(json, "true") != fg(json, "a"))
        let yaml = SyntaxHighlight.parse("# comment\nname: 1\n", language: .yaml)
        check("语法着色：YAML 注释被标出来", yaml.contains { $0.kind == .comment })
        let line = "func alpha() { let name = \"hi\" // note\n"
        let big = String(repeating: line, count: 800)
        let t0 = Date()
        let runs = SyntaxHighlight.parse(big, language: .swift)
        let rendered = SyntaxHighlight.render(SyntaxDocument(text: big, runs: runs, note: ""))
        let ms = Date().timeIntervalSince(t0) * 1000
        check("语法着色：约 3 万字在 50ms 内完成", ms < 50 && rendered.length == (big as NSString).length && runs.contains { $0.kind == .keyword }, String(format: "%.1fms", ms))
        let huge = dir.appendingPathComponent("huge.swift")
        try? Data(repeating: 0x61, count: TextPreview.syntaxCap + 4096).write(to: huge)
        let loaded = SyntaxHighlight.load(huge, language: .swift)
        check("语法着色：超过上限只读前面一段", loaded.text.utf8.count <= TextPreview.syntaxCap && !loaded.note.isEmpty, "\(loaded.text.utf8.count) \(loaded.note)")

        let md = MarkdownDoc.render("# 标题\n\n正文 **粗体**\n\n```\nlet x = 1\n```\n")
        let head = font(md, "标题"), body = font(md, "正文"), bold = font(md, "粗体"), code = font(md, "let")
        check("Markdown：标题比正文大，不再显示 #",
              md.string.contains("标题") && !md.string.contains("# 标题") && (head?.pointSize ?? 0) > (body?.pointSize ?? 100),
              "head=\(head?.pointSize ?? -1) body=\(body?.pointSize ?? -1)")
        let mdText = md.string as NSString
        let headAt = mdText.range(of: "标题"), bodyAt = mdText.range(of: "正文")
        let between = (headAt.location != NSNotFound && bodyAt.location > NSMaxRange(headAt))
            ? mdText.substring(with: NSRange(location: NSMaxRange(headAt), length: bodyAt.location - NSMaxRange(headAt))) : ""
        check("Markdown：一级标题和后面的段落分成两行", between.contains("\n"), between.replacingOccurrences(of: "\n", with: "\\n"))
        check("Markdown：粗体和代码用不同的字体",
              bold != nil && NSFontManager.shared.traits(of: bold!).contains(.boldFontMask) && code?.isFixedPitch == true,
              "bold=\(bold?.fontName ?? "nil") code=\(code?.fontName ?? "nil")")
        let note = dir.appendingPathComponent("笔记.md")
        let original = Data("hello\n".utf8)
        try? original.write(to: note)
        let edited = Data("# 标题\n".utf8)
        try? edited.write(to: note, options: .atomic)
        let back = try? FileOps.undoWithInverse(.rewritten(note, original, edited))
        check("Markdown：撤销把文件内容写回去", text(note) == "hello\n")
        if let back {
            _ = try? FileOps.undoWithInverse(back.inverse)
            check("Markdown：重做再写成新内容", text(note) == "# 标题\n")
        } else { check("Markdown：重做再写成新内容", false, "没有反向操作") }

        func png(_ url: URL, _ w: Int, _ h: Int, _ draw: (CGContext) -> Void) {
            let cs = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            draw(ctx)
            guard let img = ctx.makeImage(), let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        func sample(_ url: URL, _ x: Int, _ y: Int) -> (Int, Int, Int)? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
            let rep = NSBitmapImageRep(cgImage: img)
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
            return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
        }
        let photo = dir.appendingPathComponent("photo.png")
        png(photo, 40, 20) { ctx in
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        }
        let before = (try? Data(contentsOf: photo)) ?? Data()
        var copyOpt = ImageBatchOptions(); copyOpt.format = .jpeg
        let copied = ImageBatch.apply([photo], options: copyOpt, resolve: { _ in (.stop, false) })
        let jpeg = dir.appendingPathComponent("photo.jpg")
        check("批量图片：默认另存 JPEG，原图一个字节都不改",
              copied.created.map { $0.lastPathComponent } == ["photo.jpg"] && fm.fileExists(atPath: jpeg.path) && (try? Data(contentsOf: photo)) == before && copied.removedSources.isEmpty,
              copied.errs.joined(separator: " "))
        check("批量图片：新 JPEG 尺寸与原图一致", ImageBatch.dimensions(jpeg).map { $0 == 40 && $1 == 20 } == true, "\(ImageBatch.dimensions(jpeg).map { "\($0)x\($1)" } ?? "nil")")
        if let op = copied.undo {
            trash += (try? FileOps.undo(op)) ?? []
            check("批量图片：撤销删掉新文件，原图还在", !fm.fileExists(atPath: jpeg.path) && fm.fileExists(atPath: photo.path))
        } else { check("批量图片：撤销删掉新文件，原图还在", false, "没有撤销记录") }

        var flip = ImageBatchOptions(); flip.flipHorizontal = true
        let flipped = ImageBatch.apply([photo], options: flip, resolve: { _ in (.stop, false) })
        let flippedURL = dir.appendingPathComponent("photo" + FBString.t(" 处理", " processed") + ".png")
        let left = sample(flippedURL, 4, 10), right = sample(flippedURL, 35, 10)
        check("批量图片：水平翻转后左右对调，原图仍在",
              flipped.created.contains(where: { $0.lastPathComponent == flippedURL.lastPathComponent })
                && (left?.2 ?? 0) > 200 && (left?.0 ?? 255) < 40
                && (right?.0 ?? 0) > 200 && (right?.2 ?? 255) < 40
                && (try? Data(contentsOf: photo)) == before,
              "left=\(left.map { "\($0)" } ?? "nil") right=\(right.map { "\($0)" } ?? "nil") \(flipped.errs.joined())")
        if let op = flipped.undo { trash += (try? FileOps.undo(op)) ?? [] }

        var small = ImageBatchOptions(); small.resize = .percent(50)
        let shrunk = ImageBatch.apply([photo], options: small, resolve: { _ in (.stop, false) })
        let shrunkURL = dir.appendingPathComponent("photo" + FBString.t(" 处理", " processed") + ".png")
        check("批量图片：缩到 50%（40×20 → 20×10）", ImageBatch.dimensions(shrunkURL).map { $0 == 20 && $1 == 10 } == true && shrunk.errs.isEmpty,
              "\(ImageBatch.dimensions(shrunkURL).map { "\($0)x\($1)" } ?? "nil")")
        if let op = shrunk.undo { trash += (try? FileOps.undo(op)) ?? [] }

        let orient = dir.appendingPathComponent("orient.jpg")
        if let ctx = CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let dest = CGImageDestinationCreateWithURL(orient as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            ctx.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            if let img = ctx.makeImage() {
                CGImageDestinationAddImage(dest, img, [kCGImagePropertyOrientation: 6] as CFDictionary)
                CGImageDestinationFinalize(dest)
            }
        }
        var upright = ImageBatchOptions(); upright.format = .png
        let oriented = ImageBatch.apply([orient], options: upright, resolve: { _ in (.stop, false) })
        let uprightURL = dir.appendingPathComponent("orient.png")
        check("批量图片：按方向摆正（40×20、方向 6 → 20×40），原 JPEG 还在",
              ImageBatch.dimensions(orient).map { $0 == 20 && $1 == 40 } == true && ImageBatch.dimensions(uprightURL).map { $0 == 20 && $1 == 40 } == true && fm.fileExists(atPath: orient.path) && oriented.errs.isEmpty,
              "src=\(ImageBatch.dimensions(orient).map { "\($0)x\($1)" } ?? "nil") out=\(ImageBatch.dimensions(uprightURL).map { "\($0)x\($1)" } ?? "nil") \(oriented.errs.joined())")
        if let op = oriented.undo { trash += (try? FileOps.undo(op)) ?? [] }

        let occupied = dir.appendingPathComponent("shot.png")
        try? Data("old".utf8).write(to: occupied)
        let real = dir.appendingPathComponent("shot.jpg")
        if let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
           let dest = CGImageDestinationCreateWithURL(real as CFURL, UTType.jpeg.identifier as CFString, 1, nil), let img = { ctx.setFillColor(CGColor(red: 1, green: 1, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8)); return ctx.makeImage() }() {
            CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
        }
        var asks = 0
        var toPNG = ImageBatchOptions(); toPNG.format = .png
        let stopped = ImageBatch.apply([real], options: toPNG, resolve: { _ in asks += 1; return (.stop, false) })
        check("批量图片：同名时选停止，不产生新文件也不改原图",
              asks == 1 && stopped.cancelled && stopped.created.isEmpty && text(occupied) == "old" && fm.fileExists(atPath: real.path),
              "asks=\(asks) created=\(stopped.created.map { $0.lastPathComponent }) \(stopped.errs)")
        asks = 0
        let kept = ImageBatch.apply([real], options: toPNG, resolve: { _ in asks += 1; return (.keepBoth, true) })
        let both = dir.appendingPathComponent("shot 2.png")
        check("批量图片：同名时保留两者，得到「shot 2.png」，已有文件不变",
              asks == 1 && kept.created.map { $0.lastPathComponent } == ["shot 2.png"] && text(occupied) == "old" && fm.fileExists(atPath: both.path) && kept.errs.isEmpty,
              kept.created.map { $0.lastPathComponent }.joined() + " " + kept.errs.joined())
        if let op = kept.undo { trash += (try? FileOps.undo(op)) ?? [] }

        let a = dir.appendingPathComponent("a.jpg"), b = dir.appendingPathComponent("a.jpeg")
        for u in [a, b] {
            guard let ctx = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let dest = CGImageDestinationCreateWithURL(u as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            if let img = ctx.makeImage() { CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest) }
        }
        asks = 0
        let batch = ImageBatch.apply([a, b], options: toPNG, resolve: { _ in asks += 1; return (.stop, false) })
        check("批量图片：同一批里两个结果同名时自动改名，不弹冲突",
              asks == 0 && Set(batch.created.map { $0.lastPathComponent }) == Set(["a.png", "a 2.png"]) && fm.fileExists(atPath: a.path) && fm.fileExists(atPath: b.path),
              batch.created.map { $0.lastPathComponent }.joined(separator: ",") + " asks=\(asks) " + batch.errs.joined())
        if let op = batch.undo { trash += (try? FileOps.undo(op)) ?? [] }

        let square = dir.appendingPathComponent("square.png")
        png(square, 40, 20) { ctx in ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 20)) }
        let originalSquare = (try? Data(contentsOf: square)) ?? Data()
        var replace = ImageBatchOptions(); replace.keepOriginals = false; replace.resize = .percent(50)
        let replaced = ImageBatch.apply([square], options: replace, resolve: { _ in (.stop, false) })
        check("批量图片：取消保留原件才会改原文件（40×20 → 20×10）",
              replaced.created.isEmpty && replaced.replaced.count == 1 && ImageBatch.dimensions(square).map { $0 == 20 && $1 == 10 } == true,
              "replaced=\(replaced.replaced.count) \(ImageBatch.dimensions(square).map { "\($0)x\($1)" } ?? "nil") \(replaced.errs.joined())")
        if let op = replaced.undo, let inv = try? FileOps.undoWithInverse(op) {
            trash += inv.trashed
            check("批量图片：撤销覆盖后原图像素文件回来", (try? Data(contentsOf: square)) == originalSquare && ImageBatch.dimensions(square).map { $0 == 40 && $1 == 20 } == true)
        } else { check("批量图片：撤销覆盖后原图像素文件回来", false) }

        let app = AppState()
        let tab = app.panes[0].tab
        tab.selection = [photo]
        let one = specTitles(contextSpec(app: app, tab: tab, pane: 0, urls: [photo]))
        check("菜单：一张图片有「处理图片」", one.contains(imageBatchTitle(1)), one.suffix(6).joined(separator: " | "))
        tab.selection = [photo, square]
        let two = specTitles(contextSpec(app: app, tab: tab, pane: 0, urls: [photo, square]))
        check("菜单：两张图片写明张数", two.contains(imageBatchTitle(2)))
        let plain = specTitles(contextSpec(app: app, tab: tab, pane: 0, urls: [note]))
        check("菜单：不是图片时不出现处理图片", !plain.contains(where: { $0 == imageBatchTitle(1) || $0 == imageBatchTitle(2) }))
        tab.selection = [photo]
        let ranked = PaletteEngine.rank("process image", commands: PaletteEngine.commands(app), files: [], app: app)
        check("命令面板：英文 process image 能找到处理图片", ranked.contains { $0.title == imageBatchTitle(1) }, ranked.prefix(3).map { $0.title }.joined(separator: " | "))
        let rankedZh = PaletteEngine.rank("处理图片", commands: PaletteEngine.commands(app), files: [], app: app)
        check("命令面板：中文「处理图片」能找到同一条命令", rankedZh.contains { $0.title == imageBatchTitle(1) }, rankedZh.prefix(3).map { $0.title }.joined(separator: " | "))
        tab.selection = [note]
        check("命令面板：没选中图片时不列出处理图片", !PaletteEngine.commands(app).contains { $0.title == imageBatchTitle(1) || $0.title == imageBatchTitle(2) })
    }
}
