import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

// MARK: - v0.8 图片批量处理：转格式、改尺寸、旋转/翻转（默认生成新文件，保留原图，支持 ⌘Z 一次撤销）

enum ImageBatchFormat: String, CaseIterable, Identifiable {
    case keep, png, jpeg, heic, tiff, bmp
    var id: String { rawValue }
    var title: String {
        switch self {
        case .keep: return "保持原格式"
        case .png: return "PNG"
        case .jpeg: return "JPEG (.jpg)"
        case .heic: return "HEIC (.heic)"
        case .tiff: return "TIFF (.tiff)"
        case .bmp: return "BMP (.bmp)"
        }
    }
    var fileExtension: String? {
        switch self {
        case .keep: return nil
        case .png: return "png"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        case .tiff: return "tiff"
        case .bmp: return "bmp"
        }
    }
    var utType: CFString? {
        switch self {
        case .keep: return nil
        case .png: return UTType.png.identifier as CFString
        case .jpeg: return UTType.jpeg.identifier as CFString
        case .heic: return UTType.heic.identifier as CFString
        case .tiff: return UTType.tiff.identifier as CFString
        case .bmp: return UTType.bmp.identifier as CFString
        }
    }
}

enum ImageResizeMode: String, CaseIterable, Identifiable {
    case none, percent, maxEdge
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "保持原尺寸"
        case .percent: return "按比例缩放"
        case .maxEdge: return "限制最长边"
        }
    }
}

enum ImageTransformMode: String, CaseIterable, Identifiable {
    case none, rotateLeft, rotateRight, rotate180, flipH, flipV
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "无"
        case .rotateLeft: return "向左旋转 90°"
        case .rotateRight: return "向右旋转 90°"
        case .rotate180: return "旋转 180°"
        case .flipH: return "水平翻转"
        case .flipV: return "垂直翻转"
        }
    }
}

struct ImageBatchOptions: Equatable {
    var format: ImageBatchFormat = .keep
    var jpegQuality: Double = 0.88
    var resizeMode: ImageResizeMode = .none
    var percent: Int = 50
    var maxEdge: Int = 1920
    var transform: ImageTransformMode = .none
    var suffix: String = "_已处理"

    var hasEffect: Bool {
        format != .keep || resizeMode != .none || transform != .none
    }
}

struct ImageBatchReq: Identifiable {
    let id = UUID()
    let urls: [URL]
}

enum ImageBatchProcessor {
    /// 生成不覆盖原图的新目标路径
    static func outputURL(for src: URL, options: ImageBatchOptions) -> URL {
        let dir = src.deletingLastPathComponent()
        let ext = options.format.fileExtension ?? src.pathExtension
        let base = src.deletingPathExtension().lastPathComponent
        let cleanSuffix = options.suffix.trimmingCharacters(in: .whitespacesAndNewlines)
        let wantName: String
        if !cleanSuffix.isEmpty {
            wantName = ext.isEmpty ? "\(base)\(cleanSuffix)" : "\(base)\(cleanSuffix).\(ext)"
        } else {
            wantName = ext.isEmpty ? base : "\(base).\(ext)"
        }
        return uniqueURL(in: dir, name: wantName, copy: false)
    }

    /// 处理单张图片并写入新文件（绝不修改原图）
    static func processOne(_ src: URL, options: ImageBatchOptions) throws -> URL {
        guard let imgSrc = CGImageSourceCreateWithURL(src as CFURL, nil) else {
            throw FBError("无法读取图片「\(src.lastPathComponent)」。")
        }
        let srcType = CGImageSourceGetType(imgSrc)
        let targetType: CFString = options.format.utType ?? srcType ?? (UTType.png.identifier as CFString)
        // 读取已按 EXIF 方向摆正的像素图
        let decodeOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(imgSrc, 0, decodeOpts as CFDictionary)
                ?? CGImageSourceCreateImageAtIndex(imgSrc, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw FBError("无法解码图片「\(src.lastPathComponent)」。")
        }

        // 计算缩放后尺寸
        var w = cg.width, h = cg.height
        switch options.resizeMode {
        case .none: break
        case .percent:
            let p = max(1, min(400, options.percent))
            w = max(1, Int((Double(w) * Double(p) / 100.0).rounded()))
            h = max(1, Int((Double(h) * Double(p) / 100.0).rounded()))
        case .maxEdge:
            let limit = max(16, options.maxEdge)
            let longest = max(w, h)
            if longest > limit {
                let s = Double(limit) / Double(longest)
                w = max(1, Int((Double(w) * s).rounded()))
                h = max(1, Int((Double(h) * s).rounded()))
            }
        }

        // 旋转 90° 时交换画布宽高
        let swapWH = options.transform == .rotateLeft || options.transform == .rotateRight
        let outW = swapWH ? h : w
        let outH = swapWH ? w : h
        let needOpaque = options.format == .jpeg || options.format == .bmp
        let alpha: CGImageAlphaInfo = needOpaque ? .noneSkipLast : .premultipliedLast
        guard let ctx = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue) else {
            throw FBError("无法创建图片画布。")
        }
        ctx.interpolationQuality = .high
        if needOpaque {
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))
        }

        switch options.transform {
        case .none:
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        case .rotateLeft:
            ctx.translateBy(x: 0, y: CGFloat(outH))
            ctx.rotate(by: -.pi / 2)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        case .rotateRight:
            ctx.translateBy(x: CGFloat(outW), y: 0)
            ctx.rotate(by: .pi / 2)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        case .rotate180:
            ctx.translateBy(x: CGFloat(outW), y: CGFloat(outH))
            ctx.rotate(by: .pi)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        case .flipH:
            ctx.translateBy(x: CGFloat(outW), y: 0)
            ctx.scaleBy(x: -1, y: 1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        case .flipV:
            ctx.translateBy(x: 0, y: CGFloat(outH))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }

        guard let outImg = ctx.makeImage() else { throw FBError("无法生成输出图片。") }
        let dst = outputURL(for: src, options: options)
        guard let dest = CGImageDestinationCreateWithURL(dst as CFURL, targetType, 1, nil) else {
            throw FBError("当前系统不支持导出为该图片格式。")
        }
        var destProps: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if options.format == .jpeg || options.format == .heic {
            destProps[kCGImageDestinationLossyCompressionQuality] = options.jpegQuality
        }
        CGImageDestinationAddImage(dest, outImg, destProps as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: dst)
            throw FBError("无法写入图片「\(dst.lastPathComponent)」。")
        }
        return dst
    }

    static func process(_ urls: [URL], options: ImageBatchOptions, progress: OpProgress? = nil) -> (created: [URL], errs: [String]) {
        progress?.markRunning()
        progress?.total = urls.count
        var created: [URL] = [], errs: [String] = []
        for u in urls {
            if progress?.isCancelled == true { break }
            defer { progress?.step() }
            do { created.append(try processOne(u, options: options)) }
            catch { errs.append("「\(u.lastPathComponent)」：\(error.localizedDescription)") }
        }
        return (created, errs)
    }
}

struct ImageBatchSheet: View {
    let urls: [URL]
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss
    @State private var opt = ImageBatchOptions()

    var samplePreview: String {
        guard let first = urls.first else { return "" }
        let out = ImageBatchProcessor.outputURL(for: first, options: opt)
        return "\(first.lastPathComponent) → \(out.lastPathComponent)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "photo.stack").font(.title2).foregroundStyle(accentGrad)
                VStack(alignment: .leading, spacing: 2) {
                    Text(urls.count == 1 ? "处理图片" : "批量处理 \(urls.count) 张图片").font(.headline)
                    Text("默认生成新文件并保留原图，支持 ⌘Z 一次撤销").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            Form {
                Picker("输出格式", selection: $opt.format) {
                    ForEach(ImageBatchFormat.allCases) { Text($0.title).tag($0) }
                }
                if opt.format == .jpeg || opt.format == .heic {
                    HStack {
                        Text("压缩质量")
                        Slider(value: $opt.jpegQuality, in: 0.3...1.0, step: 0.02)
                        Text("\(Int((opt.jpegQuality * 100).rounded()))%").monospacedDigit().frame(width: 38, alignment: .trailing)
                    }
                }
                Picker("调整尺寸", selection: $opt.resizeMode) {
                    ForEach(ImageResizeMode.allCases) { Text($0.title).tag($0) }
                }
                if opt.resizeMode == .percent {
                    HStack {
                        Text("缩放比例")
                        Picker("", selection: $opt.percent) {
                            Text("25%").tag(25); Text("50%").tag(50); Text("75%").tag(75); Text("150%").tag(150)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                } else if opt.resizeMode == .maxEdge {
                    HStack {
                        Text("最长边上限")
                        Picker("", selection: $opt.maxEdge) {
                            Text("1080 px").tag(1080); Text("1920 px").tag(1920); Text("2560 px").tag(2560); Text("3840 px").tag(3840)
                        }.pickerStyle(.segmented).labelsHidden()
                    }
                }
                Picker("旋转与翻转", selection: $opt.transform) {
                    ForEach(ImageTransformMode.allCases) { Text($0.title).tag($0) }
                }
                TextField("新文件后缀", text: $opt.suffix)
            }
            .formStyle(.grouped)
            .frame(height: 240)

            HStack(spacing: 6) {
                Image(systemName: "doc.badge.plus").foregroundStyle(.secondary)
                Text("示例：\(samplePreview)").font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("生成新文件") {
                    let chosen = opt, list = urls
                    dismiss()
                    app.runImageBatch(list, options: chosen)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent).tint(accentA)
                .disabled(!opt.hasEffect)
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}
