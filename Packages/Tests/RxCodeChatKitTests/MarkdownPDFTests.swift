#if os(macOS)
import AppKit
import PDFKit
import Testing
import RxCodeChatKit

@MainActor
struct MarkdownPDFTests {
    @Test func exportsFormattedPlanAcrossPages() throws {
        _ = NSApplication.shared
        let paragraphs = (1...80).map { "Verification step \($0) validates the saved changes." }
        let markdown = """
        # Export verification

        ```mermaid
        flowchart TD
            A["Choose a plan"] --> B["Save the document"]
        ```

        | Format | Contents |
        | --- | --- |
        | Markdown | Original source |
        | PDF | Formatted pages |

        """ + "\n" + paragraphs.joined(separator: "\n\n")
        let data = try MarkdownPDF.data(for: markdown)
        let pdf = try #require(PDFDocument(data: data))
        #expect(pdf.pageCount > 1)
        let text = try #require(pdf.string)
        #expect(text.contains("Choose a plan"))
        #expect(text.contains("Formatted pages"))
        #expect(!text.contains("flowchart TD"))
        for paragraph in paragraphs { #expect(text.contains(paragraph)) }
    }
}
#endif
