import XCTest
import Darwin
import Foundation
import CmuxTerminal

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
final class TerminalControllerTerminalTextTests: XCTestCase {
    func testTailTerminalLinesPreservesSplitSuffixSemanticsWithoutFullSplit() {
        XCTAssertEqual(TerminalController.tailTerminalLines("a\nb\nc", maxLines: 2), "b\nc")
        XCTAssertEqual(TerminalController.tailTerminalLines("a\nb\n", maxLines: 2), "b\n")
        XCTAssertEqual(TerminalController.tailTerminalLines("a", maxLines: 2), "a")
        XCTAssertEqual(TerminalController.tailTerminalLines("a\nb", maxLines: 0), "")
    }

    func testTerminalTextPayloadTailsScrollbackBeforeEncoding() throws {
        let result = TerminalController.terminalTextPayload(
            from: TerminalController.TerminalTextRawSnapshot(
                viewport: nil,
                screen: "old\nscreen",
                history: "one\ntwo\nthree",
                active: "four\nfive"
            ),
            includeScrollback: true,
            lineLimit: 3
        )
        let payload = try result.get()

        XCTAssertEqual(payload.text, "three\nfour\nfive")
        XCTAssertEqual(payload.base64, Data("three\nfour\nfive".utf8).base64EncodedString())
    }

    // A real wire-format cell for managed image 0x5A00002B. Coordinates passed below are
    // scalar values from Kitty's public table, not constants supplied by the decoder.
    private func mathCell(_ row: Unicode.Scalar, _ column: Unicode.Scalar) -> String {
        "\u{10EEEE}\(row)\(column)\u{073A}\u{E0105}\u{E010A}\u{E0100}\u{E0100}\u{E0100}\u{E0100}\u{E0102}\u{E010B}"
    }

    func testMathTextKeepsRepeatedPlacementsAndRecoversPartialWrappedRows() {
        let first = mathCell("\u{0305}", "\u{0305}"), second = mathCell("\u{0305}", "\u{030D}")
        let nextRow = mathCell("\u{030D}", "\u{0305}"), last = mathCell("\u{030D}", "\u{030D}")
        let block = first + second + "\n  " + nextRow + last
        let foreign = "\u{10EEEE}\u{0305}\u{0305}"
        for (input, expected) in [
            ("…" + second + "\r\n" + nextRow + " tail", "…$$a+b$$ tail"),
            (block + block + "\n" + block, "$$a+b$$$$a+b$$\n$$a+b$$"),
            (last + "\n" + last, "$$a+b$$\n$$a+b$$"),
            (first + "\n" + second + foreign, "$$a+b$$" + foreign),
            (mathCell("\u{A8E5}", "\u{A8E5}"), "$$a+b$$"), // row and column 255
        ] {
            XCTAssertEqual(TerminalMathMarker.replacingAnchors(in: input) { id in
                id == 0x5A00_002B ? ("a+b", true, 256) : nil
            }, expected)
        }
    }

    func testMathVTExportKeepsStyleAndControlPayloadsButNeverReplaysControlsFromTeX() {
        let first = mathCell("\u{0305}", "\u{0305}"), second = mathCell("\u{0305}", "\u{030D}")
        let osc = "\u{1B}]8;;https://example.test/" + first + "\u{1B}\\"
        let reset = "\u{1B}[0m", style = "\u{1B}[38;2;70;80;90m"
        let encoded = osc + style + first + reset + "\r\n  " + style + second + reset + " tail"
        XCTAssertEqual(TerminalMathMarker.replacingAnchors(in: encoded) { _ in
            ("a\r\nb\r\u{1B}[31m\u{9B}\u{08}", false, 2)
        }, osc + style + "$a\nb\n�[31m��$" + reset + style + reset + " tail")
    }

    func testNotRunningReplyForHibernatedTerminalCarriesWakeCommand() throws {
        let workspaceID = UUID()
        let surfaceID = UUID()
        let result = TerminalController.readTextTerminalNotRunningResult(
            workspaceID: workspaceID,
            surfaceID: surfaceID,
            reason: .hibernated
        )
        guard case let .err(code, message, rawData) = result else {
            return XCTFail("expected an error reply")
        }
        let data = try XCTUnwrap(rawData as? [String: Any])
        let expectedCommand = "cmux focus-panel --workspace \(workspaceID.uuidString) --panel \(surfaceID.uuidString)"
        XCTAssertEqual(code, "surface_unavailable")
        XCTAssertEqual(data["reason"] as? String, "hibernated")
        XCTAssertEqual(data["surface_id"] as? String, surfaceID.uuidString)
        XCTAssertEqual(data["workspace_id"] as? String, workspaceID.uuidString)
        XCTAssertEqual(data["wake_command"] as? String, expectedCommand)
        XCTAssertTrue(message.contains(expectedCommand))
    }

    func testNotRunningReplyOmitsWakeCommandForSelfResolvingStates() throws {
        for reason in [TerminalSurfaceRuntimeUnavailableReason.awaitingRestore, .starting, .closing] {
            let result = TerminalController.readTextTerminalNotRunningResult(
                workspaceID: UUID(),
                surfaceID: UUID(),
                reason: reason
            )
            guard case let .err(code, _, rawData) = result else {
                return XCTFail("expected an error reply for \(reason)")
            }
            let data = try XCTUnwrap(rawData as? [String: Any])
            XCTAssertEqual(code, "surface_unavailable")
            XCTAssertEqual(data["reason"] as? String, reason.rawValue)
            XCTAssertNil(data["wake_command"], "\(reason) has no wake command")
        }
    }
}
