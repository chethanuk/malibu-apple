import Foundation
import XCTest
@testable import MacProviderCLILib
import MacProviderCore

final class MuseGlimmerOutputTests: XCTestCase {
    func testGrammarSelectsMuseForDucketsIdentityAndAtem() {
        XCTAssertEqual(ToolCallGrammar.family(modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit"), .muse)
        XCTAssertEqual(ToolCallGrammar.fromTemplateFormat("atem"), .muse)
        XCTAssertEqual(ToolCallGrammar.resolved(templateFormat: "json", modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit"), .muse)
        XCTAssertEqual(ToolCallGrammar.resolved(templateFormat: "atem", modelID: "some/other"), .muse)
    }

    func testMuseReasoningAndAnswerChannelsSplit() {
        let explicit = "<|start|>assistant to=self<|message|>plan<|eom|><|start|>assistant to=user<|message|>answer<|eot|>"
        let split = ReasoningOutput.Muse.split(explicit)
        XCTAssertEqual(split.reasoning, "plan")
        XCTAssertEqual(split.answer, "answer")
        XCTAssertTrue(split.closed)
        XCTAssertTrue(ReasoningOutput.Muse.reasoned(explicit))

        let implicit = " to=self<|message|>think<|eom|><|start|>assistant to=user<|message|>done<|eot|>"
        let implicitSplit = ReasoningOutput.Muse.split(implicit)
        XCTAssertEqual(implicitSplit.reasoning, "think")
        XCTAssertEqual(implicitSplit.answer, "done")
    }

    func testMuseUnframedAnswerHasNoReasoning() {
        let split = ReasoningOutput.Muse.split("plain answer")
        XCTAssertEqual(split.reasoning, "")
        XCTAssertEqual(split.answer, "plain answer")
        XCTAssertFalse(ReasoningOutput.Muse.reasoned("plain answer"))
    }

    func testMuseStreamingHoldsPartialMarkers() {
        let open = ReasoningOutput.Muse.splitStreamingPrefix(" to=self<|message|>thin")
        XCTAssertEqual(open.reasoning, "thin")
        XCTAssertEqual(open.answer, "")
        XCTAssertFalse(open.closed)

        let partial = ReasoningOutput.Muse.splitStreamingPrefix(" to=user<|message|>hi<")
        XCTAssertEqual(partial.answer, "hi")
        XCTAssertEqual(partial.reasoning, "")
    }

    func testMuseToolChannelBodyPassesThroughAnswer() {
        let wire = " to=self<|message|>think<|eom|><|start|>assistant to=weather<|message|><atem:function_calls>"
            + "\n<atem:invoke name=\"weather\">\n<atem:parameter name=\"city\">Paris</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls><|eot|>"
        let split = ReasoningOutput.Muse.split(wire)
        XCTAssertEqual(split.reasoning, "think")
        XCTAssertTrue(split.answer.hasPrefix("<atem:function_calls>"))
        XCTAssertFalse(split.answer.contains("<|start|>"))
        XCTAssertFalse(split.answer.contains("<|message|>"))
    }

    func testMuseAtemParserTypesBySchemaAndKeepsLiteralClosers() {
        let output = "<atem:function_calls>\n"
            + "<atem:invoke name=\"get_weather\">\n"
            + "<atem:parameter name=\"city\">Paris </atem:parameter> literal</atem:parameter>\n"
            + "<atem:parameter name=\"count\">3</atem:parameter>\n"
            + "<atem:parameter name=\"flag\">true</atem:parameter>\n"
            + "<atem:parameter name=\"opts\">{\"a\":1}</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let schema = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "city": .object(["type": .string("string")]),
                "count": .object(["type": .string("integer")]),
                "flag": .object(["type": .string("boolean")]),
                "opts": .object(["type": .string("object")]),
            ]),
        ])
        let parsed = ToolCallParser.parseToolCalls(
            rawOutput: output,
            grammar: .muse,
            modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["get_weather"],
            schemas: ["get_weather": schema]
        )
        XCTAssertEqual(parsed.toolCalls.count, 1)
        XCTAssertEqual(parsed.toolCalls.first?.functionName, "get_weather")
        let arguments = parsed.toolCalls.first?.arguments ?? ""
        let object = try? StrictJSONParser.parse(arguments, maxDepth: 16)
        guard case .object(let fields)? = object else {
            return XCTFail("arguments are not a JSON object: \(arguments)")
        }
        XCTAssertEqual(fields["city"], .string("Paris </atem:parameter> literal"))
        XCTAssertEqual(fields["count"], .int(3))
        XCTAssertEqual(fields["flag"], .bool(true))
        XCTAssertEqual(fields["opts"], .object(["a": .int(1)]))
    }

    func testMuseUndeclaredFunctionIsDropped() {
        let output = "<atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"city\">Paris</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let parsed = ToolCallParser.parseToolCalls(
            rawOutput: output,
            grammar: .muse,
            modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["other"]
        )
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertTrue(parsed.droppedMalformedCalls)
        XCTAssertEqual(parsed.droppedCalls.first?.reason, .undeclaredFunction)
    }

    func testMuseStopScopeUsesEomForLeadingReasoning() {
        let selfLead = " to=self<|message|>thinking<|eom|><|start|>assistant to=user<|message|>answer"
        XCTAssertEqual(ReasoningOutput.StopScope.afterMuseThink.answerLead(selfLead), false)
        XCTAssertEqual(ReasoningOutput.StopScope.afterMuseThink.closeTag(for: selfLead), ReasoningOutput.Muse.eom)

        let userLead = " to=user<|message|>answer"
        XCTAssertEqual(ReasoningOutput.StopScope.afterMuseThink.answerLead(userLead), true)
        XCTAssertNil(ReasoningOutput.StopScope.afterMuseThink.closeTag(for: userLead))
    }

    func testMuseStreamingHoldsImplicitHeaderPrefixes() {
        XCTAssertEqual(ReasoningOutput.Muse.splitStreamingPrefix(" t").answer, "")
        XCTAssertEqual(ReasoningOutput.Muse.splitStreamingPrefix(" to").answer, "")
        XCTAssertEqual(ReasoningOutput.Muse.splitStreamingPrefix(" t!x").answer, " t!x")
    }

    func testMuseStreamingStripsPartialSentinelBeforeTerminator() {
        let split = ReasoningOutput.Muse.splitStreamingPrefix(" to=self<|message|>plan<|eom|><")
        XCTAssertEqual(split.reasoning, "plan")
        XCTAssertEqual(split.answer, "")
        let next = ReasoningOutput.Muse.splitStreamingPrefix(
            " to=self<|message|>plan<|eom|><|start|>assistant to=self<|message|>check<|eom|>")
        XCTAssertEqual(next.reasoning, "plancheck")
        XCTAssertEqual(next.answer, "")
    }

    func testMuseReasoningHeaderWithoutAssistantRole() {
        let split = ReasoningOutput.Muse.split("<|start|>to=self<|message|>plan<|eom|>")
        XCTAssertEqual(split.reasoning, "plan")
        XCTAssertEqual(split.answer, "")
    }

    func testMuseRejectsBlankExplicitHeader() {
        let split = ReasoningOutput.Muse.split("<|start|><|message|>hi")
        XCTAssertEqual(split.reasoning, "")
        XCTAssertEqual(split.answer, "hi")
    }

    func testMuseUnclosedAtemBlockDropsMarkupAndRecordsTruncatedCall() {
        let output = "Before <atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"city\">Paris</atem:parameter>\n"
            + "</atem:invoke>\n"
        let schema = JSONValue.object([
            "type": .string("object"),
            "properties": .object(["city": .object(["type": .string("string")])]),
        ])
        let parsed = ToolCallParser.parseToolCalls(
            rawOutput: output, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["weather"], schemas: ["weather": schema])
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.cleanedContent?.trimmingCharacters(in: .whitespacesAndNewlines), "Before")
        XCTAssertEqual(parsed.droppedCalls.first?.name, "weather")
        XCTAssertEqual(parsed.droppedCalls.first?.reason, .truncatedCall)
    }

    func testMuseObjectEnumPreservesInferredScalarTypes() throws {
        let schema = JSONValue.object([
            "type": .string("object"),
            "enum": .array([.object(["count": .int(1)])]),
        ])
        let output = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\">\n"
            + "<atem:parameter name=\"count\">1</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let parsed = ToolCallParser.parseToolCalls(
            rawOutput: output, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": schema])
        let call = try XCTUnwrap(parsed.toolCalls.first)
        XCTAssertEqual(try StrictJSONParser.parse(call.arguments), .object(["count": .int(1)]))
    }

    func testMuseUnfinishedChannelHeadersAndWhitespaceTerminators() {
        XCTAssertEqual(ReasoningOutput.Muse.split("<|start|>assistant to=self").answer, "")
        XCTAssertEqual(ReasoningOutput.Muse.split("to=self").answer, "")
        XCTAssertEqual(ReasoningOutput.Muse.split("   ").answer, "   ")
        XCTAssertEqual(ReasoningOutput.Muse.split("<|start|>garbage<|message|>hi").answer, "garbagehi")
        let split = ReasoningOutput.Muse.split(
            " to=self<|message|>plan<|eom|>\n<|start|>assistant to=user<|message|>answer<|eot|>")
        XCTAssertEqual(split.reasoning, "plan")
        XCTAssertEqual(split.answer, "answer")
        XCTAssertEqual(
            ReasoningOutput.Muse.split(" to=self<|message|>plan \n<|eom|>\n").reasoning, "plan \n")
    }

    func testMuseParameterLiteralCloseAndNestedMalformedInvoke() {
        let schema = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "city": .object(["type": .string("string")]),
                "file.path": .object(["type": .string("string")]),
            ]),
        ])
        let literalClose = "<atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"city\">literal </atem:function_calls> value</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let literalParsed = ToolCallParser.parseToolCalls(
            rawOutput: literalClose, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["weather"], schemas: ["weather": schema])
        XCTAssertEqual(literalParsed.toolCalls.first?.arguments,
                       #"{"city":"literal </atem:function_calls> value"}"#)

        let dotted = "<atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"file.path\">/tmp</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let dottedParsed = ToolCallParser.parseToolCalls(
            rawOutput: dotted, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["weather"], schemas: ["weather": schema])
        XCTAssertEqual(dottedParsed.toolCalls.first?.arguments, #"{"file.path":"/tmp"}"#)

        let invalidKey = "<atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"bad<key\">x</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let invalidParsed = ToolCallParser.parseToolCalls(
            rawOutput: invalidKey, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["weather"], schemas: ["weather": schema])
        XCTAssertTrue(invalidParsed.toolCalls.isEmpty)
        XCTAssertEqual(invalidParsed.droppedCalls.first?.reason, .invalidArguments)

        let duplicateKey = "<atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"city\">x</atem:parameter>\n"
            + "<atem:parameter name=\"city\">y</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let duplicateParsed = ToolCallParser.parseToolCalls(
            rawOutput: duplicateKey, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["weather"], schemas: ["weather": schema])
        XCTAssertTrue(duplicateParsed.toolCalls.isEmpty)
        XCTAssertEqual(duplicateParsed.droppedCalls.first?.reason, .invalidArguments)

        let nested = "<atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "garbage\n"
            + "<atem:invoke name=\"weather\"><atem:parameter name=\"city\">y</atem:parameter></atem:invoke>\n"
            + "</atem:function_calls>"
        let nestedParsed = ToolCallParser.parseToolCalls(
            rawOutput: nested, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["weather"], schemas: ["weather": schema])
        XCTAssertTrue(nestedParsed.toolCalls.isEmpty)
        XCTAssertEqual(nestedParsed.droppedCalls.map(\.reason), [.malformedCall])
    }

    func testMuseStreamingEmitterDetectsCallPastLiteralClose() {
        var emitter = NativeToolCallStreamEmitter(
            modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            grammar: .muse,
            allowedFunctionNames: ["weather"],
            schemas: ["weather": JSONValue.object([
                "type": .string("object"),
                "properties": .object(["city": .object(["type": .string("string")])]),
            ])]
        )
        let output = " to=user<|message|><atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"city\">literal </atem:function_calls> value</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        XCTAssertTrue(emitter.observe(output).isEmpty)
        XCTAssertTrue(emitter.hasCompletedValidToolCall)
    }

    func testMuseNullableStringNullAndPerCallCapFailClosed() {
        let nullableSchema = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "value": .object(["type": .array([.string("string"), .string("null")])]),
            ]),
        ])
        let nullable = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\">\n"
            + "<atem:parameter name=\"value\">null</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let nullableParsed = ToolCallParser.parseToolCalls(
            rawOutput: nullable, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": nullableSchema])
        XCTAssertEqual(nullableParsed.toolCalls.first?.arguments, #"{"value":null}"#)

        let big = String(repeating: "x", count: ToolCallParser.SPEC018_ARGUMENTS_PER_CALL_BYTE_CAP + 1)
        let capped = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">1</atem:parameter></atem:invoke>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">" + big + "</atem:parameter></atem:invoke>\n"
            + "</atem:function_calls>"
        let cappedParsed = ToolCallParser.parseToolCalls(
            rawOutput: capped, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": nullableSchema])
        XCTAssertTrue(cappedParsed.toolCalls.isEmpty)
        XCTAssertEqual(cappedParsed.droppedCalls.map(\.reason), [.byteCapExceeded, .byteCapExceeded])
        XCTAssertTrue(cappedParsed.droppedMalformedCalls)

        let containerSchema = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "value": .object(["type": .string("object")]),
                "nullable": .object([
                    "anyOf": .array([
                        .object(["type": .array([.string("string"), .string("null")])]),
                        .object(["type": .string("null")]),
                    ]),
                ]),
            ]),
        ])
        let nullableBranch = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\">\n"
            + "<atem:parameter name=\"nullable\">null</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let nullableBranchParsed = ToolCallParser.parseToolCalls(
            rawOutput: nullableBranch, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": containerSchema])
        XCTAssertEqual(nullableBranchParsed.toolCalls.first?.arguments, #"{"nullable":null}"#)

        let mismatched = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\">\n"
            + "<atem:parameter name=\"value\">3</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let mismatchedParsed = ToolCallParser.parseToolCalls(
            rawOutput: mismatched, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": containerSchema])
        XCTAssertTrue(mismatchedParsed.toolCalls.isEmpty)
        XCTAssertEqual(mismatchedParsed.droppedCalls.map(\.reason), [.invalidArguments])

        let cappedProse = "before\n"
            + "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">" + big + "</atem:parameter></atem:invoke>\n"
            + "</atem:function_calls>\nafter"
        let cappedProseParsed = ToolCallParser.parseToolCalls(
            rawOutput: cappedProse, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": nullableSchema])
        XCTAssertTrue(cappedProseParsed.toolCalls.isEmpty)
        XCTAssertEqual(cappedProseParsed.droppedCalls.map(\.reason), [.byteCapExceeded])
        XCTAssertTrue(cappedProseParsed.cleanedContent?.contains("before") == true)
        XCTAssertTrue(cappedProseParsed.cleanedContent?.contains("after") == true)
    }

    func testMuseStopFilteringExemptsSelfFrames() {
        let filter = StopTokenFilter(tokens: [])
        let stops = ["STOP"]
        let selfFrames = " to=self<|message|>STOP one<|eom|>"
            + "<|start|>assistant to=self<|message|>STOP two<|eom|>"
        let withUser = selfFrames + "<|start|>assistant to=user<|message|>STOP three<|eot|>"

        let selfOnly = ModelRuntime.applyOutputFilters(
            selfFrames, stopTokenFilter: filter, requestStops: stops, reasoningOpen: .afterMuseThink)
        XCTAssertFalse(selfOnly.hitStop)
        XCTAssertEqual(selfOnly.text, selfFrames)

        let stopped = ModelRuntime.applyOutputFilters(
            withUser, stopTokenFilter: filter, requestStops: stops, reasoningOpen: .afterMuseThink)
        XCTAssertTrue(stopped.hitStop)
        XCTAssertEqual(
            stopped.text,
            selfFrames + "<|start|>assistant to=user<|message|>")
        XCTAssertNil(ModelRuntime.matchedRequestStop(
            in: selfFrames, stopTokenFilter: filter, requestStops: stops, reasoningOpen: .afterMuseThink))
        XCTAssertEqual(
            ModelRuntime.matchedRequestStop(
                in: withUser, stopTokenFilter: filter, requestStops: stops, reasoningOpen: .afterMuseThink),
            "STOP")

        var incremental = ModelRuntime.IncrementalStreamFilter(
            stopTokenFilter: filter, requestStops: stops, mode: .streamingSafePrefix(reasoningOpen: .afterMuseThink))
        let incrementalStopped = incremental.update(withUser)
        XCTAssertTrue(incrementalStopped.hitStop)
        XCTAssertEqual(incrementalStopped.text, stopped.text)
        var incrementalStream = ModelRuntime.IncrementalStreamFilter(
            stopTokenFilter: filter, requestStops: stops, mode: .streamingSafePrefix(reasoningOpen: .afterMuseThink))
        for prefix in [selfFrames, " to=self<|message|>STOP one<|eom|><|start|>assistant to=user<|message|>pre"] {
            let actual = incrementalStream.update(prefix)
            let reference = ModelRuntime.streamingSafePrefix(
                prefix, stopTokenFilter: filter, requestStops: stops, reasoningOpen: .afterMuseThink)
            XCTAssertEqual(actual.text, reference.text)
            XCTAssertEqual(actual.hitStop, reference.hitStop)
        }
    }

    func testMuseInvalidImplicitHeaderStaysProse() {
        XCTAssertEqual(ReasoningOutput.Muse.split("to= hello").answer, "to= hello")
        XCTAssertEqual(ReasoningOutput.Muse.splitStreamingPrefix(" to= hello").answer, " to= hello")
        XCTAssertEqual(ReasoningOutput.Muse.splitStreamingPrefix(" to=").answer, "")
    }

    func testMuseEnumNullPreservesStringNullAndRejectsAmbiguous() {
        let stringNull = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .array([.string("string"), .string("null")]),
                    "enum": .array([.string("null")]),
                ]),
            ]),
        ])
        let jsonNull = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .array([.string("string"), .string("null")]),
                    "enum": .array([.null]),
                ]),
            ]),
        ])
        let ambiguous = JSONValue.object([
            "type": .string("object"),
            "properties": .object([
                "value": .object([
                    "type": .array([.string("string"), .string("null")]),
                    "enum": .array([.string("null"), .null]),
                ]),
            ]),
        ])
        let output = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\">\n"
            + "<atem:parameter name=\"value\">null</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls>"
        let stringParsed = ToolCallParser.parseToolCalls(
            rawOutput: output, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": stringNull])
        XCTAssertEqual(stringParsed.toolCalls.first?.arguments, #"{"value":"null"}"#)
        let jsonParsed = ToolCallParser.parseToolCalls(
            rawOutput: output, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": jsonNull])
        XCTAssertEqual(jsonParsed.toolCalls.first?.arguments, #"{"value":null}"#)
        let ambiguousParsed = ToolCallParser.parseToolCalls(
            rawOutput: output, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: ["f": ambiguous])
        XCTAssertTrue(ambiguousParsed.toolCalls.isEmpty)
        XCTAssertEqual(ambiguousParsed.droppedCalls.map(\.reason), [.invalidArguments])
    }

    func testMuseOversizedCallsFailClosedBeforeDuplicateValidation() {
        let schema = JSONValue.object([
            "type": .string("object"),
            "properties": .object(["value": .object(["type": .string("string")])]),
        ])
        let first = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">ok</atem:parameter></atem:invoke>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">"
            + String(repeating: "x", count: ToolCallParser.SPEC018_ARGUMENTS_PER_CALL_BYTE_CAP + 1)
            + "</atem:parameter></atem:invoke>\n</atem:function_calls>"
        let huge = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">ok</atem:parameter></atem:invoke>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">"
            + String(repeating: "x", count: ToolCallParser.SPEC018_ARGUMENTS_PER_RESPONSE_BYTE_CAP + 1)
            + "</atem:parameter></atem:invoke>\n</atem:function_calls>"
        for output in [first, huge] {
            let parsed = ToolCallParser.parseToolCalls(
                rawOutput: output, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
                allowedFunctionNames: ["f"], schemas: ["f": schema])
            XCTAssertTrue(parsed.toolCalls.isEmpty)
            XCTAssertEqual(parsed.droppedCalls.map(\.reason), [.byteCapExceeded, .byteCapExceeded])
        }
    }

    func testMuseStrippingDoesNotCreateNewOpeners() {
        let block = "<atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">"
            + String(repeating: "x", count: ToolCallParser.SPEC018_ARGUMENTS_PER_CALL_BYTE_CAP + 1)
            + "</atem:parameter></atem:invoke>\n</atem:function_calls>"
        let joined = "<atem:" + block + "function_calls> tail"
        let parsed = ToolCallParser.parseToolCalls(
            rawOutput: joined, grammar: .muse, modelID: "Duckets/Muse-Glimmer-1.5-30B-MLX-4bit",
            allowedFunctionNames: ["f"], schemas: [
                "f": JSONValue.object([
                    "type": .string("object"),
                    "properties": .object(["value": .object(["type": .string("string")])]),
                ]),
            ])
        XCTAssertTrue(parsed.toolCalls.isEmpty)
        XCTAssertEqual(parsed.cleanedContent, "<atem:function_calls> tail")

        let literal = "docs mention <atem:function_calls> literally"
        XCTAssertEqual(ToolCallParser.museProseStrippingCompleteBlocks(literal), literal)
        let complete = "before <atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">x</atem:parameter></atem:invoke>\n"
            + "</atem:function_calls> after"
        XCTAssertEqual(ToolCallParser.museProseStrippingCompleteBlocks(complete), "before  after")
    }

    func testMuseStreamingVisiblePrefixSkipsCompleteBlocksAndKeepsLiteralProse() {
        let complete = "before <atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">x</atem:parameter></atem:invoke>\n"
            + "</atem:function_calls> after"
        XCTAssertEqual(ToolCallParser.museStreamingVisiblePrefix(complete), "before  after")
        let literal = "docs mention <atem:function_calls> literally"
        XCTAssertEqual(ToolCallParser.museStreamingVisiblePrefix(literal), literal)
        let pending = "before <atem:function_calls>\n<atem:invoke"
        XCTAssertEqual(ToolCallParser.museStreamingVisiblePrefix(pending), "before ")

        let streamed = "before <atem:function_calls>\n"
            + "<atem:invoke name=\"f\"><atem:parameter name=\"value\">x</atem:parameter></atem:invoke>\n"
            + "</atem:function_calls> after <atem"
        var incremental = ToolCallParser.MuseStreamingProsePrefix()
        for end in 1...streamed.count {
            let prefix = String(streamed.prefix(end))
            XCTAssertEqual(
                incremental.visiblePrefix(of: prefix),
                ToolCallParser.museStreamingVisiblePrefix(prefix),
                prefix)
        }
    }

    func testMuseAutoToolStreamFinalizationEmitsFallbackCallDeltas() throws {
        let raw = #"{"model":"Duckets/Muse-Glimmer-1.5-30B-MLX-4bit","messages":[{"role":"user","content":"test"}],"tools":[{"type":"function","function":{"name":"weather","parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}]}"#
        let request = try ChatCompletionRequest.parse(data: Data(raw.utf8))
        request.outputState.resolve(RequestOutputTraits(toolGrammar: .muse, reasoningOpen: false))
        let output = " to=user<|message|><atem:function_calls>\n"
            + "<atem:invoke name=\"weather\">\n"
            + "<atem:parameter name=\"city\">Paris</atem:parameter>\n"
            + "</atem:invoke>\n</atem:function_calls><|eot|>"
        var emitter = SerialStreamingTextEmitter(request: request)
        let accumulator = StructuredStreamingContentAccumulator(enabled: false)
        let idle = StructuredStreamingIdleState(enabled: false)
        let streamed = StreamedToolCallArgs()
        let record: (StreamChunk) -> Void = { chunk in
            if case .toolCallDelta(let delta) = chunk { streamed.note(delta) }
        }
        for end in 1...output.count {
            _ = emitter.step(
                candidate: (String(output.prefix(end)), false),
                structuredAccumulator: accumulator,
                idleState: idle,
                onChunk: record
            )
        }
        let parsed = try ModelRuntime.parseGeneratedOutput(
            filteredText: output, generatedTokenIDs: [], decode: { _ in "" }, request: request, mode: .complete(),
            defaultCompletionTokens: 25, toolCallPrefill: nil
        )
        try emitter.finish(
            finalText: output, parsed: parsed, structuredAccumulator: accumulator,
            idleState: idle, onChunk: record
        )
        XCTAssertEqual(emitter.reconciledToolCalls.count, 1)
        XCTAssertEqual(emitter.reconciledToolCalls.first?.functionName, "weather")
        let deltas = try streamed.finalDeltas(for: emitter.reconciledToolCalls).flatMap { $0 }
        XCTAssertEqual(deltas.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }, ["weather"])
        XCTAssertTrue(deltas.compactMap { ($0["function"] as? [String: Any])?["arguments"] as? String }
            .joined().contains("Paris"))
        XCTAssertEqual(Set(deltas.compactMap { $0["index"] as? Int }), [0])
    }
}
