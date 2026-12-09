#if os(macOS)
import AgentMarkdownUI
import AppKit
import SwiftUI

public enum MarkdownPDF {
    /// Lay out successive pages with the same TextKit blocks used in the plan viewer.
    public static func data(for markdown: String, images: [URL: Data] = [:]) throws -> Data {
        let style = MarkdownStyle(bodyFontSize: 12, bodyColor: .black, secondaryColor: .black.opacity(0.8),
                                  accentColor: .blue, codeTextColor: .black, codeBackground: .gray.opacity(0.08),
                                  codeHeaderBackground: .gray.opacity(0.14), borderColor: .gray,
                                  tableHeaderBackground: .gray.opacity(0.08))
        let document = MarkdownTextDocument(text: markdown, baseURL: nil, style: style,
                                            markedRanges: [], striking: false, highlightCode: false)
        let storage = NSTextStorage(attributedString: document.content)
        for request in document.images {
            guard let data = images[request.url], let image = NSImage(data: data),
                  image.size.width > 0, image.size.height > 0 else { continue }
            let scale = min(1, 510 / image.size.width, 680 / image.size.height)
            image.size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let attachment = NSTextAttachment()
            attachment.attachmentCell = NSTextAttachmentCell(imageCell: image)
            storage.addAttribute(.attachment, value: attachment, range: request.range)
        }
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)

        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let inset = page.insetBy(dx: 42, dy: 42)
        guard let consumer = CGDataConsumer(data: data), let pdf = CGContext(consumer: consumer, mediaBox: &page, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        var nextGlyph = 0
        repeat {
            let container = NSTextContainer(size: inset.size)
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            let range = layout.glyphRange(for: container)
            guard range.length > 0 || storage.length == 0 else { throw CocoaError(.fileWriteUnknown) }
            pdf.beginPDFPage(nil)
            pdf.translateBy(x: inset.minX, y: page.height - inset.minY)
            pdf.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: pdf, flipped: true)
            layout.drawBackground(forGlyphRange: range, at: .zero)
            layout.drawGlyphs(forGlyphRange: range, at: .zero)
            NSGraphicsContext.restoreGraphicsState()
            pdf.endPDFPage()
            nextGlyph = NSMaxRange(range)
        } while nextGlyph < layout.numberOfGlyphs
        pdf.closePDF()
        return data as Data
    }
}
#endif
