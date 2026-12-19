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
}
