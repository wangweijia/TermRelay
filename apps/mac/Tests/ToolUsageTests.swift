import Foundation
import XCTest
@testable import TermRelay

@MainActor
final class ToolUsageTests: XCTestCase {
    func testCodexIdentifiesWindowsByDurationInsteadOfSlot() throws {
        let payload = try json("""
            {"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":15}},
             "rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":25,"windowDurationMins":10080,"resetsAt":1730947200},
             "secondary":{"usedPercent":60,"windowDurationMins":300,"resetsAt":null}}}}
            """)
        let windows = ToolUsage.windows(from: payload, provider: .codex)
        XCTAssertEqual(windows.map(\.title), ["周额度", "5 小时额度"])
        XCTAssertEqual(windows.map(\.remainingPercent), [75, 40])
        XCTAssertEqual(windows.map(\.resetsAt), [Date(timeIntervalSince1970: 1_730_947_200), nil])

        let weeklyOnly = try json("""
            {"rateLimits":{"primary":{"usedPercent":105,"windowDurationMins":10080},"secondary":null}}
            """)
        XCTAssertEqual(ToolUsage.windows(from: weeklyOnly, provider: .codex).map(\.remainingPercent), [0])
    }

    func testCopilotShowsReportedResetDateWithoutInventingATime() throws {
        let payload = try json("""
            {"quotaSnapshots":{
              "premium_interactions":{"remainingPercentage":12.5,"resetDate":"2027-01-01","usedRequests":7,"entitlementRequests":8},
              "chat":{"isUnlimitedEntitlement":true},
              "completions":{"remainingPercentage":80,"resetDate":"2027-01-01T00:00:00.000Z"}}}
            """)
        let windows = ToolUsage.windows(from: payload, provider: .copilot)
        XCTAssertEqual(windows.map(\.remainingPercent), [12.5, nil, 80])
        XCTAssertEqual(windows[0].resetDay, "2027-01-01")
        XCTAssertEqual(windows[0].requests, .init(used: 7, included: 8))
        XCTAssertNil(windows[0].resetsAt)
        XCTAssertTrue(windows[1].unlimited)
        XCTAssertEqual(windows[2].resetsAt, Date(timeIntervalSince1970: 1_798_761_600))
    }

    func testCopilotFramingHandlesSplitHeaderAndBodyAndCoalescedNextMessage() async throws {
        let stream = AsyncThrowingStream<Data, Error>.makeStream()
        let buffer = CopilotRPCFrameBuffer(continuation: stream.continuation)
        let body = Data(#"{"quota":"额度"}"#.utf8)
        let second = Data("{}".utf8)
        let firstFrame = CopilotRPCFrameBuffer.frame(body)
        buffer.receive(firstFrame.prefix(9))
        buffer.receive(firstFrame.dropFirst(9).dropLast(2))
        buffer.receive(Data(firstFrame.suffix(2)) + CopilotRPCFrameBuffer.frame(second))
        buffer.finish()
        var iterator = stream.stream.makeAsyncIterator()
        let firstResult = try await iterator.next()
        let secondResult = try await iterator.next()
        let end = try await iterator.next()
        XCTAssertEqual(firstResult, body)
        XCTAssertEqual(secondResult, second)
        XCTAssertNil(end)
    }

    func testWebResultSerializesResetAsISO8601AndOmitsMissingFields() throws {
        let requestId = try XCTUnwrap(UUID(uuidString: "01234567-89ab-4def-8123-456789abcdef"))
        let request = RelayToolUsageResult(requestId: requestId, provider: .codex, outcome: .ok, windows: [
            .init(.init(id: "primary", title: "5 小时额度", remainingPercent: 42,
                        resetsAt: Date(timeIntervalSince1970: 1_798_761_600))),
        ])
        let payload = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(payload.object?["requestId"]?.string, "01234567-89ab-4def-8123-456789abcdef")
        let window = try XCTUnwrap(payload.object?["windows"]?.array?.first?.object)
        XCTAssertEqual(window["resetsAt"]?.string, "2027-01-01T00:00:00Z")
        XCTAssertNil(window["resetDay"])
        XCTAssertNil(window["requests"])
    }

    private func json(_ value: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(value.utf8))
    }
}
