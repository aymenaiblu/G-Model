import Foundation
import CoreGraphics
import CoreText
import AppKit
import ImageIO
import UniformTypeIdentifiers

enum AppInfo {
    static let version = "1.4.3"
    static let name = "G-Model \(version)"
    static let credit = "Developed by Aymen Aiblu"
}

/// A simple document (headings, paragraphs, bullet lists, tables, figures) written both as a paginated
/// PDF (Core Text) and as an HTML page with its figures as PNG files, for reports and the dissertation.
struct ReportDocument {
    enum Block {
        case title(String, String)
        case heading(String)
        case subheading(String)
        case paragraph(String)
        case bullets([String])
        case table([[String]], widths: [CGFloat]?)      // first row is the header
        case figure(CGImage, String)
        case note(String)
    }

    var title: String
    var blocks: [Block] = []

    mutating func add(_ b: Block) { blocks.append(b) }

    // MARK: PDF

    static let page = CGSize(width: 612, height: 792)      // US Letter
    static let margin: CGFloat = 54
    static let green = CGColor(red: 0x2E / 255.0, green: 0x6B / 255.0, blue: 0x4E / 255.0, alpha: 1)

    private static func attr(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, italic: Bool = false,
                             color: CGColor = CGColor(gray: 0.1, alpha: 1)) -> NSAttributedString {
        var font = NSFont.systemFont(ofSize: size, weight: weight)
        if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return NSAttributedString(string: s, attributes: [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color])
    }

    func writePDF(to url: URL) throws {
        var box = CGRect(origin: .zero, size: Self.page)
        let info: [CFString: Any] = [kCGPDFContextTitle: title, kCGPDFContextCreator: "\(AppInfo.name) — \(AppInfo.credit)",
                                     kCGPDFContextAuthor: "Aymen Aiblu"]
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary) else {
            throw GModelError.unsupported("Could not create the PDF report.")
        }
        let M = Self.margin, W = Self.page.width - 2 * M
        let bottom = M + 18
        var cursor: CGFloat = 0
        var pageNo = 0
        var open = false

        func newPage() {
            if open { ctx.endPDFPage() }
            ctx.beginPDFPage(nil)
            open = true
            pageNo += 1
            ctx.textMatrix = .identity
            cursor = Self.page.height - M
            // Footer
            let foot = Self.attr("\(title) · \(AppInfo.name) · \(AppInfo.credit) · page \(pageNo)", size: 7.5, color: CGColor(gray: 0.45, alpha: 1))
            let line = CTLineCreateWithAttributedString(foot)
            ctx.textPosition = CGPoint(x: M, y: M - 6)
            CTLineDraw(line, ctx)
        }

        /// Draws attributed text across pages; returns nothing, moves the cursor.
        func text(_ s: NSAttributedString, indent: CGFloat = 0, keepWithNext: CGFloat = 0) {
            let fs = CTFramesetterCreateWithAttributedString(s)
            let width = W - indent
            let full = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(location: 0, length: 0), nil,
                                                                    CGSize(width: width, height: .greatestFiniteMagnitude), nil)
            if cursor - full.height - keepWithNext < bottom && full.height + keepWithNext < Self.page.height - 2 * M { newPage() }
            var start = 0
            while start < s.length {
                if cursor - bottom < 14 { newPage() }
                let rect = CGRect(x: M + indent, y: bottom, width: width, height: cursor - bottom)
                let frame = CTFramesetterCreateFrame(fs, CFRange(location: start, length: 0), CGPath(rect: rect, transform: nil), nil)
                let vis = CTFrameGetVisibleStringRange(frame)
                if vis.length == 0 { newPage(); continue }
                let used = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(location: start, length: vis.length), nil,
                                                                        CGSize(width: width, height: .greatestFiniteMagnitude), nil)
                CTFrameDraw(frame, ctx)
                cursor -= ceil(used.height)
                start += vis.length
                if start < s.length { newPage() }
            }
        }

        func table(_ rows: [[String]], widths: [CGFloat]?) {
            guard let header = rows.first, !header.isEmpty else { return }
            let n = header.count
            let w: [CGFloat] = {
                if let ws = widths, ws.count == n { let t = ws.reduce(0, +); return ws.map { $0 / t * W } }
                // Proportional to content length, within limits.
                let lens = (0..<n).map { c in CGFloat(min(40, max(6, rows.map { $0.count > c ? $0[c].count : 0 }.max() ?? 6))) }
                let t = lens.reduce(0, +)
                return lens.map { $0 / t * W }
            }()
            let pad: CGFloat = 3
            func rowHeight(_ cells: [NSAttributedString]) -> CGFloat {
                var h: CGFloat = 0
                for (c, a) in cells.enumerated() {
                    let fs = CTFramesetterCreateWithAttributedString(a)
                    let s = CTFramesetterSuggestFrameSizeWithConstraints(fs, CFRange(location: 0, length: 0), nil,
                                                                         CGSize(width: w[c] - 2 * pad, height: .greatestFiniteMagnitude), nil)
                    h = max(h, ceil(s.height))
                }
                return h + 2 * pad
            }
            func drawRow(_ cells: [NSAttributedString], isHeader: Bool) {
                let h = rowHeight(cells)
                if cursor - h < bottom { newPage() }
                if isHeader {
                    ctx.setFillColor(CGColor(red: 0.90, green: 0.94, blue: 0.92, alpha: 1))
                    ctx.fill(CGRect(x: M, y: cursor - h, width: W, height: h))
                }
                var x = M
                for (c, a) in cells.enumerated() {
                    let rect = CGRect(x: x + pad, y: cursor - h + pad, width: w[c] - 2 * pad, height: h - 2 * pad)
                    let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(a), CFRange(location: 0, length: 0),
                                                         CGPath(rect: rect, transform: nil), nil)
                    CTFrameDraw(frame, ctx)
                    x += w[c]
                }
                ctx.setStrokeColor(CGColor(gray: 0.8, alpha: 1))
                ctx.setLineWidth(0.5)
                ctx.move(to: CGPoint(x: M, y: cursor - h))
                ctx.addLine(to: CGPoint(x: M + W, y: cursor - h))
                ctx.strokePath()
                cursor -= h
            }
            let head = header.map { Self.attr($0, size: 8.5, weight: .semibold) }
            if cursor - rowHeight(head) * 2 < bottom { newPage() }
            drawRow(head, isHeader: true)
            for r in rows.dropFirst() {
                let cells = (0..<n).map { Self.attr($0 < r.count ? r[$0] : "", size: 8.5) }
                if cursor - rowHeight(cells) < bottom {
                    newPage()
                    drawRow(head, isHeader: true)
                }
                drawRow(cells, isHeader: false)
            }
            cursor -= 8
        }

        func figure(_ img: CGImage, _ caption: String) {
            let maxH = (Self.page.height - 2 * M) * 0.48
            var w = W, h = W * CGFloat(img.height) / CGFloat(max(1, img.width))
            if h > maxH { h = maxH; w = h * CGFloat(img.width) / CGFloat(max(1, img.height)) }
            let cap = Self.attr(caption, size: 8.5, italic: true, color: CGColor(gray: 0.3, alpha: 1))
            if cursor - h - 30 < bottom { newPage() }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: CGRect(x: M + (W - w) / 2, y: cursor - h, width: w, height: h))
            cursor -= h + 4
            text(cap)
            cursor -= 10
        }

        newPage()
        for b in blocks {
            switch b {
            case .title(let t, let sub):
                text(Self.attr(t, size: 20, weight: .bold, color: Self.green))
                cursor -= 4
                text(Self.attr(sub, size: 10, color: CGColor(gray: 0.35, alpha: 1)))
                cursor -= 6
                ctx.setStrokeColor(Self.green)
                ctx.setLineWidth(1)
                ctx.move(to: CGPoint(x: M, y: cursor))
                ctx.addLine(to: CGPoint(x: M + W, y: cursor))
                ctx.strokePath()
                cursor -= 14
            case .heading(let h):
                cursor -= 8
                text(Self.attr(h, size: 13.5, weight: .bold, color: Self.green), keepWithNext: 60)
                cursor -= 4
            case .subheading(let h):
                cursor -= 2
                text(Self.attr(h, size: 10.5, weight: .semibold), keepWithNext: 40)
                cursor -= 3
            case .paragraph(let p):
                text(Self.attr(p, size: 9.5))
                cursor -= 6
            case .note(let p):
                text(Self.attr(p, size: 8.5, italic: true, color: CGColor(gray: 0.35, alpha: 1)))
                cursor -= 6
            case .bullets(let items):
                for i in items {
                    text(Self.attr("•  " + i, size: 9.5), indent: 8)
                    cursor -= 2
                }
                cursor -= 4
            case .table(let rows, let widths):
                table(rows, widths: widths)
            case .figure(let img, let cap):
                figure(img, cap)
            }
        }
        if open { ctx.endPDFPage() }
        ctx.closePDF()
    }

    // MARK: HTML

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    static func png(_ img: CGImage, to url: URL) {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, img, nil)
        CGImageDestinationFinalize(d)
    }

    /// Writes `<base>.html` with its figures in `<base>_images/`.
    func writeHTML(to url: URL) throws {
        let base = url.deletingPathExtension().lastPathComponent
        let imgDir = url.deletingLastPathComponent().appendingPathComponent("\(base)_images", isDirectory: true)
        var h = """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>\(Self.esc(title))</title>
        <style>
        body{font:15px/1.55 -apple-system,system-ui,sans-serif;color:#1a1a1a;max-width:860px;margin:32px auto;padding:0 16px}
        h1{color:#2E6B4E;margin-bottom:4px}h2{color:#2E6B4E;margin-top:32px;border-bottom:1px solid #d5e3db;padding-bottom:4px}
        .sub{color:#555}table{border-collapse:collapse;width:100%;font-size:13px;margin:8px 0 16px}
        th,td{border-bottom:1px solid #ddd;padding:5px 6px;text-align:left;vertical-align:top}th{background:#e6efe9}
        figure{margin:16px 0}figure img{max-width:100%;border-radius:6px}figcaption{font-style:italic;color:#555;font-size:13px}
        .note{color:#555;font-style:italic;font-size:13px}footer{margin-top:40px;color:#777;font-size:12px}
        </style></head><body>

        """
        var fig = 0
        for b in blocks {
            switch b {
            case .title(let t, let sub): h += "<h1>\(Self.esc(t))</h1><p class=\"sub\">\(Self.esc(sub))</p>\n"
            case .heading(let t): h += "<h2>\(Self.esc(t))</h2>\n"
            case .subheading(let t): h += "<h3>\(Self.esc(t))</h3>\n"
            case .paragraph(let p): h += "<p>\(Self.esc(p))</p>\n"
            case .note(let p): h += "<p class=\"note\">\(Self.esc(p))</p>\n"
            case .bullets(let items): h += "<ul>" + items.map { "<li>\(Self.esc($0))</li>" }.joined() + "</ul>\n"
            case .table(let rows, _):
                guard let head = rows.first else { continue }
                h += "<table><tr>" + head.map { "<th>\(Self.esc($0))</th>" }.joined() + "</tr>"
                for r in rows.dropFirst() { h += "<tr>" + r.map { "<td>\(Self.esc($0))</td>" }.joined() + "</tr>" }
                h += "</table>\n"
            case .figure(let img, let cap):
                fig += 1
                try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
                let name = String(format: "figure_%02d.png", fig)
                Self.png(img, to: imgDir.appendingPathComponent(name))
                h += "<figure><img src=\"\(base)_images/\(name)\" alt=\"\(Self.esc(cap))\"><figcaption>\(Self.esc(cap))</figcaption></figure>\n"
            }
        }
        h += "<footer>\(Self.esc(AppInfo.name)) · \(Self.esc(AppInfo.credit))</footer></body></html>\n"
        try h.write(to: url, atomically: true, encoding: .utf8)
    }

    /// PDF, Word and HTML side by side (`<base>.pdf`, `<base>.docx`, `<base>.html`, `<base>_images/`).
    func write(folder: URL, base: String) throws -> URL {
        let pdf = folder.appendingPathComponent("\(base).pdf")
        try writePDF(to: pdf)
        try? writeDOCX(to: folder.appendingPathComponent("\(base).docx"))
        try writeHTML(to: folder.appendingPathComponent("\(base).html"))
        return pdf
    }

    // MARK: Figures

    /// Contact sheet of up to `count` evenly spaced input images.
    static func contactSheet(_ images: [URL], count: Int = 12, columns: Int = 4) -> CGImage? {
        guard !images.isEmpty else { return nil }
        let k = min(count, images.count)
        let pick = (0..<k).map { images[Int(Double($0) * Double(images.count) / Double(k))] }
        let cellW = 400, cellH = 300, gap = 8
        let rows = Int(ceil(Double(k) / Double(columns)))
        let W = columns * cellW + (columns + 1) * gap, H = rows * cellH + (rows + 1) * gap
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        ctx.interpolationQuality = .high
        for (i, u) in pick.enumerated() {
            guard let src = CGImageSourceCreateWithURL(u as CFURL, nil),
                  let t = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                        kCGImageSourceThumbnailMaxPixelSize: 600,
                                                                        kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary) else { continue }
            let r = i / columns, c = i % columns
            let x = gap + c * (cellW + gap), y = H - (gap + (r + 1) * cellH + r * gap)
            let s = min(Double(cellW) / Double(t.width), Double(cellH) / Double(t.height))
            let w = Double(t.width) * s, h = Double(t.height) * s
            ctx.draw(t, in: CGRect(x: Double(x) + (Double(cellW) - w) / 2, y: Double(y) + (Double(cellH) - h) / 2, width: w, height: h))
        }
        return ctx.makeImage()
    }
}
