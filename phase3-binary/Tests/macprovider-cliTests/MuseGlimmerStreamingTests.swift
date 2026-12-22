import Foundation
import XCTest
@testable import MacProviderCLILib
import MacProviderCore

/// The Muse scanners over texts that a model or a quoted document can make
/// ambiguous, and the streamed steps against the whole-text functions.
final class MuseGlimmerStreamingTests: XCTestCase {
    private typealias Muse = ReasoningOutput.Muse
    private static let model = "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit"
    private static let schema = JSONValue.object([
        "type": .string("object"),
        "properties": .object(["v": .object(["type": .string("string")])]),
    ])

    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    private static func block(_ value: String, key: String = "v", tool: String = "f") -> String {
        "<atem:function_calls>\n<atem:invoke name=\"\(tool)\">\n"
            + "<atem:parameter name=\"\(key)\">\(value)</atem:parameter>\n</atem:invoke>\n</atem:function_calls>"
    }

    private func parse(_ raw: String, schema: JSONValue = MuseGlimmerStreamingTests.schema) -> ToolCallParser.ParsedToolCalls {
        ToolCallParser.parseToolCalls(
            rawOutput: raw, grammar: .muse, modelID: Self.model, allowedFunctionNames: ["f"], schemas: ["f": schema])
    }

    private func values(_ parsed: ToolCallParser.ParsedToolCalls) throws -> [JSONValue?] {
        try parsed.toolCalls.map {
            guard case .object(let fields) = try StrictJSONParser.parse($0.arguments) else { return nil }
            return fields["v"]
        }
    }

    // MARK: - ATEM blocks

    func testOpenerInProseOpensNoBlock() throws {
        let prose = "The <atem:function_calls> tag starts a call.\n"
        XCTAssertEqual(try values(parse(prose + Self.block("x"))), [.string("x")])
        XCTAssertEqual(parse(prose + Self.block("x")).leadingContent, prose)
        let plain = parse(prose)
        XCTAssertTrue(plain.toolCalls.isEmpty)
        XCTAssertFalse(plain.droppedMalformedCalls)
        XCTAssertEqual(try values(parse("<atem:function_calls>" + Self.block("x"))), [.string("x")])
    }

    func testAnEmptyBlockIsMarkup() {
        let parsed = parse("a <atem:function_calls>\n</atem:function_calls> b")
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.cleanedContent, "a  b")
        XCTAssertEqual(ToolCallParser.museProseStrippingCompleteBlocks("a <atem:function_calls></atem:function_calls> b"), "a  b")
    }

    func testValuesKeepLiteralMarkup() throws {
        for value in [
            "</atem:parameter></atem:function_calls>", "</atem:parameter> </atem:parameter>", "</atem:invoke>",
            "<atem:function_calls>\n<atem:invoke name=\"f\">", "<|eom|><|start|>assistant to=self<|message|>x",
            "a < b << c <atem", "```\n\"quoted\n", "é\u{0301}🙂\r\n", "",
        ] {
            XCTAssertEqual(try values(parse(Self.block(value) + "\n" + Self.block("next"))), [.string(value), .string("next")], value)
        }
    }

    func testAMalformedInvokeKeepsLaterBlocks() throws {
        let next = "\n" + Self.block("next")
        for (bad, reason) in [
            (Self.block("x", key: ""), ToolCallParser.DroppedToolCall.Reason.invalidArguments),
            (Self.block("x", key: "bad<key"), .invalidArguments),
            (Self.block("x", key: String(repeating: "k", count: 400)), .malformedCall),
            (Self.block("x", tool: ""), .malformedCall),
            (Self.block("x", tool: "bad name"), .malformedCall),
            ("<atem:function_calls><atem:invoke name=\"f</atem:function_calls>", .malformedCall),
            ("<atem:function_calls><atem:invoke name=\"f\"><atem:parameter name=\"v\"x></atem:function_calls>", .malformedCall),
        ] {
            let parsed = parse(bad + next)
            XCTAssertEqual(try values(parsed), [.string("next")], bad)
            XCTAssertEqual(parse(bad).droppedCalls.map(\.reason), [reason], bad)
        }
    }

    func testLongNamesAndGapsKeepTheBlockGenuine() throws {
        let key = String(repeating: "k", count: 256)
        let schema = JSONValue.object(["type": .string("object"), "properties": .object([
            key: .object(["type": .string("string")]), "v": .object(["type": .string("string")]),
        ])])
        let gap = String(repeating: " \n", count: 200)
        let raw = "<atem:function_calls>\(gap)<atem:invoke name=\"f\">\(gap)<atem:parameter name=\"\(key)\">a \"</atem:parameter>\(gap)"
            + "<atem:parameter name=\"v\">b</atem:parameter>\(gap)</atem:invoke>\(gap)</atem:function_calls>\n" + Self.block("next")
        let parsed = parse(raw, schema: schema)
        XCTAssertEqual(try values(parsed), [.string("b"), .string("next")])
        let marking = QuotedCallMarkup.Incremental(grammar: .muse)
        var text = ""
        for character in raw {
            text.append(character)
            guard marking.marking(text) == QuotedCallMarkup.marking(text, grammar: .muse) else { return XCTFail(text) }
        }
    }

    /// A call the parser accepts can come back as history.
    func testReplayedCallsKeepEveryArgumentName() throws {
        let schema = JSONValue.object(["type": .string("object"), "properties": .object([:])])
        for key in ["$filter", "user.name", "file path", "k&'>"] {
            let call = try XCTUnwrap(parse(Self.block("x", key: key), schema: schema).toolCalls.first, key)
            func history(_ model: String) throws -> [ChatMessage] {
                let body: [String: Any] = ["model": model, "messages": [
                    ["role": "user", "content": "go"],
                    ["role": "assistant", "content": NSNull(), "tool_calls": [
                        ["id": call.id, "type": "function", "function": ["name": "f", "arguments": call.arguments]],
                    ]],
                    ["role": "tool", "tool_call_id": call.id, "content": "ok"],
                ]]
                return try ChatCompletionRequest.parse(data: JSONSerialization.data(withJSONObject: body)).messages
            }
            XCTAssertNoThrow(try ToolPromptRenderer.renderMessages(history(Self.model), grammar: .muse), key)
            XCTAssertThrowsError(try ToolPromptRenderer.renderMessages(history(Self.model), grammar: .glm), key)
        }
    }

    // MARK: - Frames

    func testLiteralValues() throws {
        func value(_ raw: String, _ schema: String) throws -> JSONValue? {
            let object = try StrictJSONParser.parse(#"{"type":"object","properties":{"v":"# + schema + "}}")
            return try values(parse(Self.block(raw), schema: object)).first ?? nil
        }
        XCTAssertEqual(try value(" null", #"{"type":["string","null"],"enum":[" null",null]}"#), .string(" null"))
        XCTAssertEqual(try value("null", #"{"type":["string","null"]}"#), .null)
        XCTAssertEqual(try value("0x10", #"{"type":"number"}"#), .string("0x10"))
        XCTAssertEqual(try value("1.5", #"{"type":"number"}"#), .double(1.5))
    }

    func testMarkersThatFrameNothingLeaveTheText() {
        XCTAssertEqual(Muse.split("hello<|start|>").answer, "hello")
        XCTAssertEqual(Muse.split("hello<|start|> world").answer, "hello world")
        XCTAssertEqual(Muse.split("a<|message|>b").answer, "ab")
        XCTAssertEqual(Muse.split("Sure.<|start|>assistant to=user<|message|>Yes").answer, "Sure.\(Muse.frameBreak)Yes")
        XCTAssertEqual(Muse.split(" to=self <|message|>plan<|eom|>").reasoning, "plan")
        XCTAssertEqual(Muse.split("<|start|>assistant to=user \n<|message|>hi").answer, "hi")
        XCTAssertEqual(Muse.split(" to=self<|message|>plan<|eom|><|start|>").answer, "")
        for tail in ["hi", "<|start|>hi", "<|start|><|message|>hi"] {
            let unframed = Muse.split(" to=self<|message|>plan<|eom|>" + tail)
            XCTAssertEqual(unframed.reasoning, "plan", tail)
            XCTAssertEqual(unframed.answer, "hi", tail)
        }
        let explicit = Muse.split("\n<|start|>assistant to=self<|message|>plan<|eom|>")
        XCTAssertEqual(explicit.reasoning, "plan")
        XCTAssertEqual(explicit.answer, "")
    }

    /// `text` as the decoder gives markers the model spelled in ordinary tokens.
    private static func spelled(_ text: String) -> String {
        text.replacingOccurrences(of: "|>", with: "|\(ControlTextShield.markString)>")
    }

    func testSpelledChannelMarkersInACallArgumentAreData() throws {
        let value = "x<|eot|><|start|>assistant to=self<|message|>y"
        let call = Self.block(Self.spelled(value))
        let split = Muse.split(" to=f<|message|>" + call + "<|eot|><|start|>assistant to=self<|message|>plan<|eom|>")
        XCTAssertEqual(split.answer, call)
        XCTAssertEqual(split.reasoning, "plan")
        XCTAssertEqual(try values(parse(split.answer)).map { value -> String? in
            guard case .string(let text)? = value else { return nil }
            return ControlTextShield.strip(text)
        }, [value])
    }

    /// The markers themselves always frame, whatever ATEM text is open: a
    /// quoted or cut opener cannot turn later reasoning into content or calls.
    func testAnOpenBlockHidesNoLaterFrame() throws {
        let plan = "maybe " + Self.block("planned")
        for opener in ["<atem:function_calls>\n<atem:invoke name=\"f\">", "A call starts `<atem:function_calls><atem:invoke name=\"`.\n"] {
            let split = Muse.split(" to=user<|message|>" + opener + "<|eom|><|start|>assistant to=self<|message|>" + plan
                + "<|eom|><|start|>assistant to=f<|message|>" + Self.block("real") + "<|eot|>")
            XCTAssertEqual(split.answer, opener + Muse.frameBreak + Self.block("real"))
            XCTAssertEqual(split.reasoning, plan)
            XCTAssertEqual(try values(parse(QuotedCallMarkup.marking(split.answer, grammar: .muse))), [.string("real")])
        }
    }

    /// Quoting, an open block and a stop candidate do not leak across frames.
    func testEachFrameIsAMessageOfItsOwn() throws {
        let call = "<|eom|><|start|>assistant to=f<|message|>" + Self.block("x") + "<|eot|>"
        for prose in ["Run:\n```\nls\n```", "> note", "Checking \"foo", "Code:\n\n    ls", "Checking `foo`", "Checking `foo"] {
            let parsed = parse(QuotedCallMarkup.marking(Muse.split(" to=user<|message|>" + prose + call).answer, grammar: .muse))
            XCTAssertEqual(try values(parsed), [.string("x")], prose)
            XCTAssertEqual(ControlTextShield.strip(parsed.leadingContent), prose)
        }
        for cut in ["", "\n<atem:parameter name=\"v\">rm a"] {
            let answer = Muse.split(" to=f<|message|><atem:function_calls>\n<atem:invoke name=\"f\">" + cut
                + "<|eom|><|start|>assistant to=user<|message|>Retrying." + call).answer
            XCTAssertEqual(try values(parse(answer)), [.string("x")], cut)
            let plain = ControlTextShield.strip(ToolCallParser.museProseStrippingCompleteBlocks(answer))
            XCTAssertEqual(plain, "<atem:function_calls>\n<atem:invoke name=\"f\">" + cut + "Retrying.")
        }
        // The output cannot write a frame break itself.
        let mark = ControlTextShield.markString
        XCTAssertEqual(Muse.split("a" + mark + mark + mark + "b").answer, "a" + mark + "b")
        XCTAssertEqual(Muse.split("a<|eom|>" + mark + "b").answer, "a" + Muse.frameBreak + "b")
    }

    func testReasoningTokenCountCoversEveryReasoningFrame() {
        let text = " to=self<|message|>ab<|eom|><|start|>assistant to=user<|message|>hi<|eom|><|start|>to=self<|message|>cd<|eom|>"
        let scalars = Array(text)
        let count = Muse.reasoningTokenCount(tokenIDs: Array(scalars.indices)) { String($0.map { scalars[$0] }) }
        XCTAssertEqual(count, 4)
        XCTAssertEqual(Muse.reasoningTokenCount(tokenIDs: [0, 1]) { _ in "plain" }, 0)
    }

    func testAQuotedBlockStaysInAReplyWithoutTools() {
        let quoted = "Example:\n```\n" + Self.block("x") + "\n```\n"
        XCTAssertEqual(ControlTextShield.strip(ToolCallParser.museProseStrippingCompleteBlocks(quoted + Self.block("y") + "Done.")), quoted + "Done.")
    }

    // MARK: - Request stops

    func testRequestStopsReadTheCleanAnswer() {
        let filter = StopTokenFilter(tokens: [])
        func matched(_ text: String, _ stops: [String]) -> String? {
            ModelRuntime.matchedRequestStop(in: text, stopTokenFilter: filter, requestStops: stops, reasoningOpen: .afterMuseThink)
        }
        XCTAssertNil(matched(" to=user<|message|>hi", ["user", "to="]))
        XCTAssertNil(matched(" to=self<|message|>STOP<|eom|>", ["STOP"]))
        XCTAssertEqual(matched(" to=user<|message|>a STOP b END", ["END", "STOP"]), "STOP")
        let twoFrames = " to=user<|message|>ST<|eom|><|start|>assistant to=user<|message|>OP"
        XCTAssertEqual(matched(twoFrames, ["STOP"]), "STOP")
        let cut = ModelRuntime.applyOutputFilters(
            twoFrames, stopTokenFilter: filter, requestStops: ["STOP"], reasoningOpen: .afterMuseThink)
        XCTAssertEqual(cut.text, " to=user<|message|>")
        // A stop that may still complete in a later frame is held.
        let stream = ModelRuntime.IncrementalStreamFilter(
            stopTokenFilter: filter, requestStops: ["STOP"], mode: .streamingSafePrefix(reasoningOpen: .afterMuseThink))
        let raw = " to=user<|message|>aST<|eom|><|start|>assistant to=self<|message|>plan<|eom|><|start|>assistant to=user<|message|>OP b"
        for end in 1...raw.count {
            let sent = Muse.splitStreamingPrefix(stream.update(String(raw.prefix(end))).text)
            XCTAssertTrue(["", "a"].contains(sent.answer), sent.answer)
            XCTAssertEqual(sent.reasoning, "")
        }
    }

    // MARK: - Streaming

    private static let pieces = [
        "the", " cat", "\n", " ", "\"", "`", ControlTextShield.markString, "\n```\n", "<", "é", "🙂", "STOP", "ST", "OP", " to=self", " to=user", " to=f", "to",
        "assistant", "<|start|>", "<|start|>assistant to=self<|message|>", "<|start|>assistant to=user<|message|>",
        "<|start|>assistant to=f<|message|>", "<|message|>", "<|eom|>", "<|eot|>", "<|e", "<atem:", "function_calls>",
        "<atem:function_calls>", "</atem:function_calls>", "<atem:invoke name=\"", "f\">", "<atem:parameter name=\"v\">",
        "</atem:parameter>", "</atem:invoke>", block("x"), block("a</atem:parameter> " + spelled("<|eom|>") + " b"),
    ]

    /// Every step of the incremental scanners equals the whole-text function,
    /// also after a decoder revised its tail, and streamed text never has to
    /// be taken back.
    func testIncrementalStepsMatchTheWholeText() {
        var rng = Seeded(state: 20_261_222)
        let filter = StopTokenFilter(tokens: ["<|end_of_text|>"])
        for _ in 0..<40 {
            var split = IncrementalMuseReasoningSplit()
            var answerOnly = IncrementalMuseReasoningSplit(keepsReasoning: false)
            var prose = ToolCallParser.MuseStreamingProsePrefix()
            let marking = QuotedCallMarkup.Incremental(grammar: .muse)
            let stream = ModelRuntime.IncrementalStreamFilter(
                stopTokenFilter: filter, requestStops: ["STOP", "cat the"],
                mode: .streamingSafePrefix(reasoningOpen: .afterMuseThink))
            var text = ""
            var last = (reasoning: "", answer: "")
            for _ in 0..<40 {
                text += Self.pieces.randomElement(using: &rng)!
                let revised = Int.random(in: 0..<5, using: &rng) == 0
                for candidate in revised ? [text + "\u{FFFD}", text] : [text] {
                    let whole = Muse.splitStreamingPrefix(candidate)
                    guard split.splitStreamingPrefix(candidate) == whole,
                          answerOnly.splitStreamingPrefix(candidate).answer == whole.answer,
                          prose.visiblePrefix(of: candidate) == ToolCallParser.museStreamingVisiblePrefix(candidate),
                          marking.marking(candidate) == QuotedCallMarkup.marking(candidate, grammar: .muse)
                    else { return XCTFail(candidate.debugDescription) }
                    let actual = stream.update(candidate)
                    let reference = ModelRuntime.streamingSafePrefix(
                        candidate, stopTokenFilter: filter, requestStops: ["STOP", "cat the"], reasoningOpen: .afterMuseThink)
                    guard actual == reference else { return XCTFail("stops \(candidate.debugDescription)") }
                }
                let whole = Muse.splitStreamingPrefix(text)
                guard whole.reasoning.utf8.starts(with: last.reasoning.utf8), whole.answer.utf8.starts(with: last.answer.utf8)
                else { return XCTFail("retracted \(text.debugDescription)") }
                last = (whole.reasoning, whole.answer)
                let final = Muse.split(text)
                guard final.reasoning.utf8.starts(with: whole.reasoning.utf8), final.answer.utf8.starts(with: whole.answer.utf8)
                else { return XCTFail("final \(text.debugDescription)") }
                let visible = ToolCallParser.museStreamingVisiblePrefix(text)
                guard ToolCallParser.museProseStrippingCompleteBlocks(text).utf8.starts(with: visible.utf8)
                else { return XCTFail("prose \(text.debugDescription)") }
            }
        }
    }

    /// Whole-emitter runs: the incremental emitter sends what the whole-text
    /// one sends, and both end at the final parse.
    func testEmitterStreamsTheFinalReply() throws {
        let tools = #","tools":[{"type":"function","function":{"name":"f","parameters":{"type":"object","properties":{"v":{"type":"string"}}}}}]"#
        let plan = " to=self<|message|>plan `x<|eom|>"
        for (withTools, output) in [
            (false, plan + "<|start|>assistant to=user<|message|>The <atem:function_calls> tag. " + Self.block("x") + " after<|eot|>"),
            (false, "plain <atem:function_calls>\n<atem:invoke name=\"f\"> unclosed"),
            (true, plan + "<|start|>assistant to=user<|message|>The <atem:function_calls> tag, then text.<|eot|>"),
            (true, plan + "<|start|>assistant to=user<|message|>Look: <|eom|><|start|>assistant to=f<|message|>" + Self.block("a" + Self.spelled("<|eom|>")) + "<|eot|>"),
            (false, "Example:\n```\n" + Self.block("x") + "\n```\nDone."),
            (true, " to=user<|message|>\nI'll check." + Self.block("x", tool: "other") + "<|eot|>"),
            (true, " to=user<|message|>\nI'll check.<atem:function_calls>\n<atem:invoke name=\"f\">"),
            // Text committed from an earlier frame leaves no quoting behind.
            (true, " to=user<|message|>Run:\n```\nls\n```<|eom|><|start|>assistant to=user<|message|>" + String(repeating: "word ", count: 60)
                + Self.block("x") + "<|eot|>"),
            (true, " to=user<|message|>Run:\n```\nls\n```<|eom|><|start|>assistant to=user<|message|>" + String(repeating: "word ", count: 60)
                + "\n```\n" + Self.block("x") + "\n```\nDone.<|eot|>"),
            (true, "Use `<atem:function_calls>`.\n" + Self.block("x")),
        ] {
            let raw = #"{"model":"\#(Self.model)","messages":[{"role":"user","content":"test"}]\#(withTools ? tools : "")}"#
            let request = try ChatCompletionRequest.parse(data: Data(raw.utf8))
            request.outputState.resolve(RequestOutputTraits(toolGrammar: .muse, reasoningOpen: false))
            let parsed = try ModelRuntime.parseGeneratedOutput(
                filteredText: output, generatedTokenIDs: [], decode: { _ in "" }, request: request, mode: .complete(),
                defaultCompletionTokens: 1, toolCallPrefill: nil)
            for reference in [false, true] {
                var emitter = SerialStreamingTextEmitter(request: request)
                if reference { emitter = emitter.usingReferenceText() }
                let accumulator = StructuredStreamingContentAccumulator(enabled: false)
                let idle = StructuredStreamingIdleState(enabled: false)
                var content = ""
                var reasoning = ""
                let record: (StreamChunk) -> Void = { chunk in
                    if case .content(let text) = chunk { content += text }
                    if case .reasoning(let text) = chunk { reasoning += text }
                }
                steps: for end in 1...output.count {
                    switch emitter.step(
                        candidate: (String(output.prefix(end)), false), structuredAccumulator: accumulator,
                        idleState: idle, onChunk: record) {
                    case .more: continue
                    default: break steps
                    }
                }
                try emitter.finish(
                    finalText: output, parsed: parsed, structuredAccumulator: accumulator, idleState: idle, onChunk: record)
                XCTAssertEqual(ControlTextShield.strip(content).trimmingCharacters(in: .whitespacesAndNewlines),
                               ControlTextShield.strip(parsed.content)!.trimmingCharacters(in: .whitespacesAndNewlines), output)
                XCTAssertEqual(reasoning, parsed.reasoningContent ?? "", output)
                XCTAssertEqual(emitter.reconciledToolCalls.map(\.arguments), parsed.toolCalls.map(\.arguments), output)
            }
        }
    }

    /// Long bodies cost time linear in their length.
    func testLongBodiesStreamInLinearTime() {
        var split = IncrementalMuseReasoningSplit(keepsReasoning: false)
        let stream = ModelRuntime.IncrementalStreamFilter(
            stopTokenFilter: StopTokenFilter(tokens: ["<|end_of_text|>"]), requestStops: ["STOP"],
            mode: .streamingSafePrefix(reasoningOpen: .afterMuseThink))
        var text = " to=self<|message|>"
        var steps = 0
        for frame in 0..<2 {
            for _ in 0..<4_000 {
                text += "word < "
                steps += 1
                XCTAssertFalse(stream.update(text).hitStop)
                _ = split.splitStreamingPrefix(text)
            }
            if frame == 0 { text += "<|eom|><|start|>assistant to=user<|message|>" }
        }
        XCTAssertEqual(split.restartCount, 0)
        XCTAssertLessThan(stream.scannedUTF8, steps * 600)
    }
}
