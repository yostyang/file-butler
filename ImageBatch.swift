import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - v0.8 批量图片：转换格式、缩放、翻转
// 默认另存为新文件，原图保留。只有用户取消「保留原件」才会替换原文件。
// 同名走现有的冲突选择（保留两者 / 停止 / 替换）。新文件和替换都可以整批撤销。

enum ImageFormat: String, Equatable, CaseIterable {
    case keep, jpeg, png, tiff, heic, gif
    var title: String {
        switch self {
        case .keep: return FBString.t("保持原格式", "Keep format")
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .tiff: return "TIFF"
        case .heic: return "HEIC"
        case .gif: return "GIF"
        }
    }
    var fileExtension: String? {
        switch self {
        case .keep: return nil
        case .jpeg: return "jpg"
        case .png: return "png"
        case .tiff: return "tiff"
        case .heic: return "heic"
        case .gif: return "gif"
        }
    }
    var uti: CFString? {
        switch self {
        case .keep: return nil
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .png: return UTType.png.identifier as CFString
        case .tiff: return UTType.tiff.identifier as CFString
        case .heic: return UTType.heic.identifier as CFString
        case .gif: return UTType.gif.identifier as CFString
        }
    }
}

enum ImageResize: Equatable {
    case none
    case percent(Int)
    case maxEdge(Int)
    case fit(Int, Int)
}

struct ImageBatchOptions: Equatable {
    var format: ImageFormat = .keep
    var resize: ImageResize = .none
    var flipHorizontal = false
    var flipVertical = false
    /// 默认真：生成新文件，不改原图。
    var keepOriginals = true
}

struct ImagePlanItem: Equatable {
    var src: URL
    var dst: URL
    var replaceExisting: Bool
    var removeSource: Bool
}

struct ImagePlan: Equatable {
    var items: [ImagePlanItem] = []
    var cancelled = false
}

struct ImageBatchOutcome {
    var created: [URL] = []
    var replaced: [(URL, URL)] = []   // 被换掉的位置 → 废纸篓里的旧内容
    var removedSources: [(URL, URL)] = []
    var errs: [String] = []
    var cancelled = false
    var undo: UndoOp? {
        var ops: [UndoOp] = []
        if !removedSources.isEmpty { ops.append(.trashed(removedSources)) }
        for pair in replaced { ops.append(.replacedFile(pair.0, pair.1)) }
        if !created.isEmpty { ops.append(.created(created)) }
        if ops.isEmpty { return nil }
        return ops.count == 1 ? ops[0] : .group(ops)
    }
}

enum ImageBatch {
    static func outputName(source: URL, format: ImageFormat, keepOriginals: Bool) -> String {
        let ns = source.lastPathComponent as NSString
        let base = ns.deletingPathExtension
        let srcExt = ns.pathExtension
        let ext = format.fileExtension ?? srcExt
        let sameExt = format.fileExtension == nil || format.fileExtension?.lowercased() == srcExt.lowercased()
        // 保留原件且扩展名不变时，自然名字就是原文件自己。改成「名称 处理.扩展名」，绝不写回原路径。
        if keepOriginals && sameExt {
            let stem = base + FBString.t(" 处理", " processed")
            return ext.isEmpty ? stem : stem + "." + ext
        }
        return ext.isEmpty ? base : base + "." + ext
    }

    static func targetPixels(width: Int, height: Int, resize: ImageResize) -> (Int, Int) {
        let w = max(width, 1), h = max(height, 1)
        switch resize {
        case .none:
            return (w, h)
        case .percent(let p):
            let f = max(1, min(p, 800))
            return (max(1, w * f / 100), max(1, h * f / 100))
        case .maxEdge(let edge):
            let e = max(1, min(edge, 16000))
            let long = max(w, h)
            if long <= e { return (w, h) }
            let s = Double(e) / Double(long)
            return (max(1, Int((Double(w) * s).rounded())), max(1, Int((Double(h) * s).rounded())))
        case .fit(let tw, let th):
            let bw = max(1, min(tw, 16000)), bh = max(1, min(th, 16000))
            let s = min(Double(bw) / Double(w), Double(bh) / Double(h))
            return (max(1, Int((Double(w) * s).rounded())), max(1, Int((Double(h) * s).rounded())))
        }
    }

    static func canEncode(_ format: ImageFormat) -> Bool {
        guard let uti = format.uti else { return true }
        guard let ids = CGImageDestinationCopyTypeIdentifiers() as? [String] else { return true }
        return ids.contains(uti as String)
    }

    static func validate(_ options: ImageBatchOptions) -> String? {
        switch options.resize {
        case .percent(let p) where p < 1 || p > 800:
            return FBString.t("百分比请填 1 到 800。", "Enter a percent from 1 to 800.")
        case .maxEdge(let e) where e < 1 || e > 16000:
            return FBString.t("长边请填 1 到 16000 像素。", "Enter a max edge from 1 to 16000 pixels.")
        case .fit(let w, let h) where w < 1 || h < 1 || w > 16000 || h > 16000:
            return FBString.t("宽和高请填 1 到 16000 像素。", "Enter a width and height from 1 to 16000 pixels.")
        default: break
        }
        if !canEncode(options.format) {
            return FBString.t("这台 Mac 不能写入 \(options.format.title)。", "This Mac can’t write \(options.format.title).")
        }
        return nil
    }

    static func dimensions(_ url: URL) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if w <= 0 || h <= 0 { return nil }
        if [5, 6, 7, 8].contains(o) { return (h, w) }
        return (w, h)
    }

    /// 先规划每一张的目标名字。exists / resolve 可注入（测试和冲突对话框都走这里）。
    static func plan(_ urls: [URL], options: ImageBatchOptions, exists: @escaping (String) -> Bool, resolve: (String) -> (Conflict, Bool)) -> ImagePlan {
        var plan = ImagePlan()
        var reserved = Set<String>()
        var sticky: Conflict?
        func taken(_ u: URL) -> Bool { reserved.contains(u.standardizedFileURL.path) || exists(u.path) }
        for raw in urls {
            let src = raw.standardizedFileURL
            guard isImageFile(src) else { continue }
            let dir = src.deletingLastPathComponent()
            var name = outputName(source: src, format: options.format, keepOriginals: options.keepOriginals)
            var dst = dir.appendingPathComponent(name).standardizedFileURL
            let inPlace = !options.keepOriginals && dst.path == src.path
            if inPlace {
                reserved.insert(dst.path)
                plan.items.append(ImagePlanItem(src: src, dst: dst, replaceExisting: true, removeSource: false))
                continue
            }
            if reserved.contains(dst.path) {
                dst = uniqueURL(in: dir, name: name, copy: false, taken: taken).standardizedFileURL
                name = dst.lastPathComponent
            }
            var replace = false
            if exists(dst.path) && dst.path != src.path {
                let choice: Conflict
                if let s = sticky { choice = s }
                else {
                    let (c, all) = resolve(dst.lastPathComponent)
                    choice = c
                    if all { sticky = c }
                }
                switch choice {
                case .stop:
                    plan.cancelled = true
                    return plan
                case .skip:
                    continue
                case .keepBoth:
                    dst = uniqueURL(in: dir, name: name, copy: false, taken: taken).standardizedFileURL
                case .replace:
                    if reserved.contains(dst.path) {
                        dst = uniqueURL(in: dir, name: name, copy: false, taken: taken).standardizedFileURL
                    } else {
                        replace = true
                    }
                }
            }
            reserved.insert(dst.path)
            let remove = !options.keepOriginals && dst.path != src.path
            plan.items.append(ImagePlanItem(src: src, dst: dst, replaceExisting: replace, removeSource: remove))
        }
        return plan
    }

    static func render(_ src: URL, options: ImageBatchOptions) throws -> Data {
        guard let source = CGImageSourceCreateWithURL(src as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw FBError(FBString.t("无法读取图片。", "Couldn’t read the image."))
        }
        let upright = try uprightImage(source)
        let (tw, th) = targetPixels(width: upright.width, height: upright.height, resize: options.resize)
        guard tw > 0, th > 0, tw <= 16000, th <= 16000 else {
            throw FBError(FBString.t("目标尺寸无效。", "The target size isn’t valid."))
        }
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw FBError(FBString.t("无法处理图片。", "Couldn’t process the image."))
        }
        ctx.interpolationQuality = .high
        let sourceType = CGImageSourceGetType(source) as String?
        let opaque = outputIsOpaque(options.format, sourceType: sourceType)
        if opaque {
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: tw, height: th))
        }
        ctx.translateBy(x: options.flipHorizontal ? CGFloat(tw) : 0, y: options.flipVertical ? CGFloat(th) : 0)
        ctx.scaleBy(x: options.flipHorizontal ? -1 : 1, y: options.flipVertical ? -1 : 1)
        ctx.draw(upright, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let image = ctx.makeImage() else { throw FBError(FBString.t("无法处理图片。", "Couldn’t process the image.")) }
        let uti = options.format.uti ?? (sourceType as CFString?)
        guard let uti else { throw FBError(FBString.t("无法确定图片格式。", "Couldn’t tell the image format.")) }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
            throw FBError(FBString.t("无法写入 \(options.format.title)。", "Couldn’t write \(options.format.title)."))
        }
        var props: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if options.format == .jpeg || options.format == .heic || (options.format == .keep && opaque) {
            props[kCGImageDestinationLossyCompressionQuality] = 0.9
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw FBError(FBString.t("无法写入图片。", "Couldn’t write the image.")) }
        return data as Data
    }

    static func apply(_ urls: [URL], options: ImageBatchOptions, progress: OpProgress? = nil, exists: ((String) -> Bool)? = nil, resolve: ((String) -> (Conflict, Bool))? = nil) -> ImageBatchOutcome {
        let exists = exists ?? { FileOps.lexists($0) }
        let resolve = resolve ?? { _ in (.keepBoth, false) }
        progress?.markRunning()
        progress?.conflictsLeft = conflictCount(urls, options: options, exists: exists)
        let planned = plan(urls, options: options, exists: exists, resolve: { name in
            let result = resolve(name)
            if let p = progress { p.conflictsLeft = max(0, p.conflictsLeft - 1) }
            return result
        })
        var out = ImageBatchOutcome()
        out.cancelled = planned.cancelled
        progress?.total = planned.items.count
        let fm = FileManager.default
        for item in planned.items {
            if progress?.isCancelled == true { out.cancelled = true; break }
            defer { progress?.step() }
            let tmp = FileOps.replaceTempURL(in: item.dst.deletingLastPathComponent())
            do {
                let data = try render(item.src, options: options)
                try data.write(to: tmp, options: .atomic)
                if item.replaceExisting {
                    let trashed = try FileOps.commitReplace(tmp: tmp, dst: item.dst)
                    if let trashed { out.replaced.append((item.dst, trashed)) }
                } else {
                    try fm.moveItem(at: tmp, to: item.dst)
                    out.created.append(item.dst)
                }
                if item.removeSource {
                    var trashed: NSURL?
                    try fm.trashItem(at: item.src, resultingItemURL: &trashed)
                    if let trashed = trashed as URL? { out.removedSources.append((item.src, trashed)) }
                }
            } catch {
                try? fm.removeItem(at: tmp)
                if progress?.isCancelled == true { out.cancelled = true; break }
                out.errs.append("「\(item.src.lastPathComponent)」：\(error.localizedDescription)")
            }
        }
        return out
    }

    /// 会弹出冲突对话框的张数（原地覆盖和本批自动改名的不算）。给「应用到全部」用。
    static func conflictCount(_ urls: [URL], options: ImageBatchOptions, exists: @escaping (String) -> Bool) -> Int {
        var reserved = Set<String>()
        var n = 0
        func taken(_ u: URL) -> Bool { reserved.contains(u.standardizedFileURL.path) || exists(u.path) }
        for raw in urls {
            let src = raw.standardizedFileURL
            guard isImageFile(src) else { continue }
            let dir = src.deletingLastPathComponent()
            var dst = dir.appendingPathComponent(outputName(source: src, format: options.format, keepOriginals: options.keepOriginals)).standardizedFileURL
            if !options.keepOriginals && dst.path == src.path { reserved.insert(dst.path); continue }
            if reserved.contains(dst.path) {
                dst = uniqueURL(in: dir, name: dst.lastPathComponent, copy: false, taken: taken).standardizedFileURL
            }
            if exists(dst.path) && dst.path != src.path { n += 1 }
            reserved.insert(dst.path)
        }
        return n
    }

    /// 先按长边上限解码（避免超大图占满内存），再按 EXIF 方向把像素转正。
    private static func uprightImage(_ source: CGImageSource) throws -> CGImage {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let long = max(max(w, h), 1)
        let cap = min(long, 12000)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: cap,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let raw = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            throw FBError(FBString.t("无法读取图片。", "Couldn’t read the image."))
        }
        return applyOrientation(raw, orientation)
    }

    /// EXIF 方向。6 是手机竖拍最常见的「顺时针 90°」。
    private static func applyOrientation(_ image: CGImage, _ orientation: Int) -> CGImage {
        if orientation <= 1 || orientation > 8 { return image }
        let w = image.width, h = image.height
        let swap = orientation >= 5
        let dw = swap ? h : w, dh = swap ? w : h
        guard let ctx = CGContext(data: nil, width: dw, height: dh, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        switch orientation {
        case 2:
            ctx.translateBy(x: CGFloat(dw), y: 0); ctx.scaleBy(x: -1, y: 1)
        case 3:
            ctx.translateBy(x: CGFloat(dw), y: CGFloat(dh)); ctx.rotate(by: .pi)
        case 4:
            ctx.translateBy(x: 0, y: CGFloat(dh)); ctx.scaleBy(x: 1, y: -1)
        case 5:
            ctx.scaleBy(x: 1, y: -1)
            ctx.rotate(by: -.pi / 2)
            ctx.translateBy(x: CGFloat(-w), y: CGFloat(-h))
        case 6:
            ctx.translateBy(x: 0, y: CGFloat(w)); ctx.rotate(by: -.pi / 2)
        case 7:
            ctx.scaleBy(x: -1, y: 1)
            ctx.rotate(by: .pi / 2)
        case 8:
            ctx.translateBy(x: CGFloat(h), y: 0); ctx.rotate(by: .pi / 2)
        default:
            break
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    private static func outputIsOpaque(_ format: ImageFormat, sourceType: String?) -> Bool {
        switch format {
        case .jpeg, .heic: return true
        case .keep:
            return sourceType == UTType.jpeg.identifier || sourceType == UTType.heic.identifier
        default: return false
        }
    }
}

func imageBatchTitle(_ count: Int) -> String {
    if count <= 1 { return FBString.t("处理图片…", "Process Image…") }
    return FBString.t("处理 \(count) 张图片…", "Process \(count) Images…")
}

// MARK: - 表单（AppKit，和批量重命名一样固定排版）

final class ImageBatchPanel: NSObject, NSTextFieldDelegate {
    let urls: [URL]
    private weak var app: AppState?
    let window: NSWindow
    private let format = NSPopUpButton()
    private let resize = NSPopUpButton()
    private let percent = NSTextField()
    private let edge = NSTextField()
    private let width = NSTextField()
    private let height = NSTextField()
    private let percentLabel = NSTextField(labelWithString: "")
    private let edgeLabel = NSTextField(labelWithString: "")
    private let widthLabel = NSTextField(labelWithString: "")
    private let heightLabel = NSTextField(labelWithString: "")
    private let flipH = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let flipV = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let keep = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let okButton = NSButton(title: "", target: nil, action: nil)
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private var detail: [NSView] = []

    init(urls: [URL], app: AppState) {
        self.urls = urls
        self.app = app
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        window.title = FBString.t("处理图片", "Process Images")
        build()
        refresh()
    }

    func present(on host: NSWindow) {
        host.beginSheet(window, completionHandler: nil)
    }
    func close() {
        if let p = window.sheetParent { p.endSheet(window) } else { window.orderOut(nil) }
    }
    @objc func cancelAction(_ s: Any?) { app?.closeImageBatch() }
    @objc func commitAction(_ s: Any?) {
        let options = readOptions()
        if let err = ImageBatch.validate(options) {
            hint.stringValue = err
            hint.textColor = .systemRed
            NSSound.beep()
            return
        }
        let urls = self.urls
        app?.closeImageBatch()
        app?.applyImageBatch(urls, options)
    }
    @objc func changed(_ s: Any?) { refresh() }
    func controlTextDidChange(_ n: Notification) { refresh() }

    func readOptions() -> ImageBatchOptions {
        var o = ImageBatchOptions()
        o.format = ImageFormat.allCases[max(0, min(ImageFormat.allCases.count - 1, format.indexOfSelectedItem))]
        let mode = resize.indexOfSelectedItem
        func num(_ f: NSTextField) -> Int { Int(f.stringValue.trimmingCharacters(in: .whitespaces)) ?? -1 }
        switch mode {
        case 1: o.resize = .percent(num(percent))
        case 2: o.resize = .maxEdge(num(edge))
        case 3: o.resize = .fit(num(width), num(height))
        default: o.resize = .none
        }
        o.flipHorizontal = flipH.state == .on
        o.flipVertical = flipV.state == .on
        o.keepOriginals = keep.state == .on
        return o
    }

    private func place(_ v: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, in c: NSView) {
        v.frame = NSRect(x: x, y: y, width: w, height: h)
        c.addSubview(v)
    }
    private func build() {
        let W: CGFloat = 480, L: CGFloat = 20, R: CGFloat = 460
        let c = FlippedView(frame: NSRect(x: 0, y: 0, width: W, height: 100))
        c.setAccessibilityIdentifier("ib-panel")
        var y: CGFloat = 18
        let title = NSTextField(labelWithString: imageBatchTitle(urls.count))
        title.font = .boldSystemFont(ofSize: 13)
        place(title, L, y, R - L, 18, in: c); y += 30
        func row(_ label: String, _ control: NSView, _ id: String, h: CGFloat = 24) {
            let l = NSTextField(labelWithString: label)
            l.alignment = .right
            place(l, L, y + 3, 88, 17, in: c)
            control.setAccessibilityIdentifier(id)
            place(control, 116, y, R - 116, h, in: c)
            y += h + 10
        }
        format.addItems(withTitles: ImageFormat.allCases.map { $0.title })
        format.target = self; format.action = #selector(changed(_:))
        row(FBString.t("格式", "Format"), format, "ib-format")
        resize.addItems(withTitles: [
            FBString.t("不改变尺寸", "Don’t resize"),
            FBString.t("按百分比", "Percent"),
            FBString.t("限制长边", "Max edge"),
            FBString.t("适合宽高", "Fit width and height"),
        ])
        resize.target = self; resize.action = #selector(changed(_:))
        row(FBString.t("尺寸", "Size"), resize, "ib-resize")
        percentLabel.stringValue = FBString.t("百分比", "Percent")
        edgeLabel.stringValue = FBString.t("长边", "Max edge")
        widthLabel.stringValue = FBString.t("宽", "Width")
        heightLabel.stringValue = FBString.t("高", "Height")
        for (f, id, ph) in [(percent, "ib-percent", "100"), (edge, "ib-edge", "1920"), (width, "ib-width", "1280"), (height, "ib-height", "720")] as [(NSTextField, String, String)] {
            f.placeholderString = ph
            f.delegate = self
            f.setAccessibilityIdentifier(id)
            f.cell?.isScrollable = true
        }
        detail = [percentLabel, percent, edgeLabel, edge, widthLabel, heightLabel, width, height]
        for v in detail { c.addSubview(v) }
        let detailY = y
        percentLabel.frame = NSRect(x: 116, y: detailY + 3, width: 52, height: 17)
        percent.frame = NSRect(x: 172, y: detailY, width: 72, height: 22)
        edgeLabel.frame = NSRect(x: 116, y: detailY + 3, width: 52, height: 17)
        edge.frame = NSRect(x: 172, y: detailY, width: 72, height: 22)
        widthLabel.frame = NSRect(x: 116, y: detailY + 3, width: 24, height: 17)
        width.frame = NSRect(x: 142, y: detailY, width: 64, height: 22)
        heightLabel.frame = NSRect(x: 214, y: detailY + 3, width: 24, height: 17)
        height.frame = NSRect(x: 240, y: detailY, width: 64, height: 22)
        y += 32
        flipH.title = FBString.t("水平翻转", "Flip horizontal")
        flipV.title = FBString.t("垂直翻转", "Flip vertical")
        flipH.setAccessibilityIdentifier("ib-flip-h")
        flipV.setAccessibilityIdentifier("ib-flip-v")
        flipH.target = self; flipH.action = #selector(changed(_:)); flipH.sizeToFit()
        flipV.target = self; flipV.action = #selector(changed(_:)); flipV.sizeToFit()
        place(flipH, 116, y, flipH.frame.width, 18, in: c)
        place(flipV, 116 + flipH.frame.width + 16, y, flipV.frame.width, 18, in: c)
        y += 28
        keep.title = FBString.t("保留原件，另存为新文件", "Keep originals, save as new files")
        keep.state = .on
        keep.setAccessibilityIdentifier("ib-keep")
        keep.target = self; keep.action = #selector(changed(_:)); keep.sizeToFit()
        place(keep, 116, y, min(keep.frame.width, R - 116), 18, in: c)
        y += 28
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.setAccessibilityIdentifier("ib-hint")
        place(hint, L, y, R - L, 44, in: c)
        y += 52
        okButton.title = FBString.t("处理", "Process")
        cancelButton.title = FBString.t("取消", "Cancel")
        okButton.target = self; okButton.action = #selector(commitAction(_:)); okButton.keyEquivalent = "\r"
        cancelButton.target = self; cancelButton.action = #selector(cancelAction(_:)); cancelButton.keyEquivalent = "\u{1b}"
        okButton.setAccessibilityIdentifier("ib-ok")
        cancelButton.setAccessibilityIdentifier("ib-cancel")
        for b in [cancelButton, okButton] { b.bezelStyle = .rounded; b.sizeToFit(); b.frame.size.width = max(b.frame.width, 84) }
        place(okButton, R - okButton.frame.width, y, okButton.frame.width, okButton.frame.height, in: c)
        place(cancelButton, okButton.frame.minX - 12 - cancelButton.frame.width, y, cancelButton.frame.width, cancelButton.frame.height, in: c)
        y += okButton.frame.height + 18
        c.frame.size.height = y
        window.contentView = c
        window.setContentSize(c.frame.size)
    }
    private func refresh() {
        let mode = resize.indexOfSelectedItem
        percentLabel.isHidden = mode != 1; percent.isHidden = mode != 1
        edgeLabel.isHidden = mode != 2; edge.isHidden = mode != 2
        widthLabel.isHidden = mode != 3; width.isHidden = mode != 3
        heightLabel.isHidden = mode != 3; height.isHidden = mode != 3
        let options = readOptions()
        if let err = ImageBatch.validate(options) {
            hint.stringValue = err
            hint.textColor = .systemRed
            okButton.isEnabled = false
            return
        }
        okButton.isEnabled = true
        hint.textColor = .secondaryLabelColor
        if options.keepOriginals {
            hint.stringValue = FBString.t("将处理 \(urls.count) 张图片，另存为新文件，原图保留。同名时询问保留两者、停止或替换。整批可以用 ⌘Z 撤销。",
                                          "Will process \(urls.count) images as new files and keep the originals. Name conflicts ask to keep both, stop, or replace. ⌘Z undoes the batch.")
        } else {
            hint.stringValue = FBString.t("将处理 \(urls.count) 张图片，并替换原文件。原文件会先进废纸篓，可以用 ⌘Z 找回。",
                                          "Will process \(urls.count) images and replace the originals. Originals go to the Trash first and ⌘Z can bring them back.")
        }
    }
}
