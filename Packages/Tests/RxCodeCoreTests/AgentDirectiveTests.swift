import Testing
@testable import RxCodeCore

struct AgentDirectiveTests {
    /// Compact description of the parsed segments, for readable expectations.
    private func describe(_ text: String) -> [String] {
        AgentDirective.segments(in: text).map { segment in
            switch segment {
            case .text(let text): "text:\(text)"
            case .directive(let directive): "directive:\(directive.title ?? "")"
            }
        }
    }

    @Test func standaloneCompletionParsesItsTitle() throws {
        let source = #"::browser-complete{title="Located Workspace profile photo settings"}"#
        let segments = AgentDirective.segments(in: source)
        #expect(segments.count == 1)
        guard case .directive(let directive) = try #require(segments.first) else {
            Issue.record("Expected a directive")
            return
        }
        #expect(directive.name == "browser-complete")
        #expect(directive.isActivityCompletion)
        #expect(directive.title == "Located Workspace profile photo settings")
        #expect(directive.source == source)

        #expect(describe(source + "\n") == ["directive:Located Workspace profile photo settings"])
    }

    @Test func surroundingTextIsKept() {
        #expect(describe("Before\n::browser-complete{title=\"Done\"}\nAfter") == [
            "text:Before\n", "directive:Done", "text:After",
        ])
        #expect(describe("Before\r\n::browser-complete{title=\"Done\"}\r\nAfter") == [
            "text:Before\r\n", "directive:Done", "text:After",
        ])
    }

    @Test func textGluedAfterTheClosingBraceStartsANewSegment() {
        // Codex can deliver the next message without a line break.
        #expect(describe(#"::browser-complete{title="Uploaded and verified Chippy cover"}The cover is uploaded."#) == [
            "directive:Uploaded and verified Chippy cover", "text:The cover is uploaded.",
        ])
        #expect(describe(#"::browser-complete{title="A"}::browser-complete{title="B"}"#) == [
            "directive:A", "directive:B",
        ])
    }

    @Test func directivesInsideCodeOrProseStayText() {
        for text in [
            "```text\n::browser-complete{title=\"Example\"}\n```",
            "~~~\n::browser-complete{title=\"Example\"}\n~~~\n",
            "Emit ::browser-complete{title=\"X\"} when you finish.",
            "    ::browser-complete{title=\"Indented code\"}",
            "::browser-complete\nwithout attributes",
            "::git-commit{cwd=\"/repo\"}",
            "::browser-complete{title:\"Malformed\"}",
            "::browser-complete{title=\"Spans\nlines\"}",
            "std::vector and ::ffff:192.0.2.1",
        ] {
            #expect(describe(text) == ["text:\(text)"], "\(text)")
        }
        // Inline code with triple backticks is not a fence.
        #expect(describe("```inline``` code\n::browser-complete{title=\"Done\"}") == [
            "text:```inline``` code\n", "directive:Done",
        ])
    }

    @Test func aDirectiveStillArrivingIsOmitted() {
        #expect(describe("Done.\n::browser-complete{title=\"Disabled the") == ["text:Done.\n"])
        #expect(describe("::browser-comp").isEmpty)
        #expect(describe("::browser-complete").isEmpty)
        #expect(describe("::browser-complete{title=").isEmpty)
        #expect(describe("Text ending in ::").count == 1)
    }

    @Test func attributeSyntaxVariants() throws {
        let source = #"::browser-complete[Fallback label]{#done .a .b flag key=value single='It\'s' title="Say \"hi\""}"#
        guard case .directive(let directive) = try #require(AgentDirective.segments(in: source).first) else {
            Issue.record("Expected a directive")
            return
        }
        #expect(directive.label == "Fallback label")
        #expect(directive.attributes == [
            "id": "done", "class": "a b", "flag": "", "key": "value", "single": "It's", "title": "Say \"hi\"",
        ])
        #expect(directive.title == "Say \"hi\"")

        #expect(describe("::browser-complete[Stopped browser work]") == ["directive:Stopped browser work"])
        #expect(describe("::browser-complete{ title = 'Spaced out' }") == ["directive:Spaced out"])
        #expect(describe("::browser-complete{}") == ["directive:"])
    }

    @Test func textWithoutDirectivesIsReturnedWhole() {
        #expect(describe("Plain **Markdown**") == ["text:Plain **Markdown**"])
        #expect(AgentDirective.segments(in: "").isEmpty)
    }
}
