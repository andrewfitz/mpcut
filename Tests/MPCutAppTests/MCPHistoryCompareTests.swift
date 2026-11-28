import AppKit
import Foundation
import MPCutCore
import XCTest
@testable import MPCutApp

@MainActor
final class MCPHistoryCompareTests: XCTestCase {
    private func withEditor(_ run: (ProjectSession, MCPLocalControl) async throws -> Void) async throws {
        _ = NSApplication.shared
        let name = "mpcut-history-" + UUID().uuidString
        let directory = "/tmp/" + name
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(atPath: directory)
        }
        let preferences = EditorPreferences(defaults: defaults)
        preferences.historyLimit = 10
        preferences.useAnalysisSidecars = false
        let sessions = ProjectSessions(preferences: preferences)
        let session = sessions.session(for: nil)
        let window = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        sessions.register(session, window: window)
        defer { sessions.windowClosed(session); window.close() }
        let bridge = MCPLocalControl(sessions: sessions, socket: MCPSocket(directory: directory))
        preferences.localMCPEnabled = true
        bridge.observeSetting()
        defer { bridge.stop() }
        try await run(session, bridge)
    }

    private func history(_ session: ProjectSession, _ bridge: MCPLocalControl) async throws -> (index: Int, token: String) {
        let response = try await bridge.perform(tool: "history_read", arguments: ["project_handle": session.mcpHandle])
        return (try XCTUnwrap(response["cursor"] as? Int), try XCTUnwrap(response["history_token"] as? String))
    }

    private func comparison(_ session: ProjectSession, _ bridge: MCPLocalControl, index: Int, token: String,
                            offset: Int = 0, limit: Int = 100) async throws -> [String: Any] {
        let response = try await bridge.perform(tool: "history_editor_compare", arguments: [
            "project_handle": session.mcpHandle, "expected_revision": session.mcpRevision,
            "history_index": index, "history_token": token, "offset": offset, "limit": limit
        ])
        return try XCTUnwrap(response["comparison"] as? [String: Any])
    }

    private func sourceURL() throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "ProRes-2997", withExtension: "mov", subdirectory: "Fixtures"))
    }

    func testComparisonReturnsEditableSequenceIDAndOmitsItForRemovedClip() async throws {
        try await withEditor { session, bridge in
            let editor = session.editor
            let source = try sourceURL()
            let duration = RationalTime(numerator: 3003, denominator: 30000)
            let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cut")
            try editor.openProject([
                .init(id: "removed-clip", file: source.path, from: .zero, to: duration),
                .init(id: "retained-clip", file: source.path, from: .zero, to: duration)
            ], at: project)
            let deadline = ContinuousClock.now + .seconds(15)
            while editor.isBusy {
                guard ContinuousClock.now < deadline else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNil(editor.alert)
            let before = try await history(session, bridge)
            let removed = try XCTUnwrap(editor.mcpClipIDs.first).uuidString
            _ = try await bridge.perform(tool: "sequence_clip_edit", arguments: [
                "project_handle": session.mcpHandle, "expected_revision": session.mcpRevision,
                "operation_id": UUID().uuidString, "action": "delete_clip", "occurrence": removed
            ])

            let state = try await bridge.perform(tool: "project_editor_state_read", arguments: ["project_handle": session.mcpHandle])
            let live = try XCTUnwrap((state["clips"] as? [[String: Any]])?.first)
            let retained = try XCTUnwrap(live["id"] as? String)
            XCTAssertEqual(live["document_id"] as? String, "retained-clip")
            XCTAssertNotEqual(retained, "retained-clip")

            let historyNow = try await history(session, bridge)
            let first = try await comparison(session, bridge, index: before.index, token: historyNow.token, limit: 1)
            let changed = try XCTUnwrap((first["changes"] as? [[String: Any]])?.first)
            XCTAssertEqual(changed["kind"] as? String, "modified")
            for side in ["before", "after"] {
                let item = try XCTUnwrap(changed[side] as? [String: Any])
                XCTAssertEqual(item["index"] as? Int, side == "before" ? 1 : 0)
                XCTAssertEqual(item["document_id"] as? String, "retained-clip")
                XCTAssertEqual(item["occurrence_id"] as? String, retained)
            }
            let next = try XCTUnwrap(first["next_offset"] as? Int)
            let second = try await comparison(session, bridge, index: before.index, token: historyNow.token, offset: next, limit: 1)
            let historical = try XCTUnwrap((second["changes"] as? [[String: Any]])?.first)
            XCTAssertEqual(historical["kind"] as? String, "removed")
            let removedClip = try XCTUnwrap(historical["before"] as? [String: Any])
            XCTAssertEqual(removedClip["document_id"] as? String, "removed-clip")
            XCTAssertNil(removedClip["occurrence_id"])
            XCTAssertNil(historical["after"])
            XCTAssertEqual(editor.historyCursor, historyNow.index)

            let current = try XCTUnwrap(changed["after"] as? [String: Any])
            let split = try await bridge.perform(tool: "timeline_item_split", arguments: [
                "project_handle": session.mcpHandle, "expected_revision": session.mcpRevision,
                "operation_id": UUID().uuidString, "occurrence": try XCTUnwrap(current["occurrence_id"]),
                "space": "source", "time": "1001/30000"
            ])
            XCTAssertEqual(split["left"] as? String, retained)
            XCTAssertEqual(editor.sequenceClips.count, 2)
        }
    }

    func testComparisonReturnsCurrentMulticamAssemblyEditTarget() async throws {
        try await withEditor { session, bridge in
            session.isMulticam = true
            let source = try sourceURL()
            let media = try CutEngine(useSidecar: false).inspectMulticamSource(source)
            session.multicam.confirmSetup(drafts: [.init(source: .init(id: "wide", file: source.path), media: media)],
                                          opening: "wide", audio: .none)
            let before = try await history(session, bridge)
            let range = try XCTUnwrap(session.multicam.project?.range)
            XCTAssertTrue(session.multicam.edit("Repeat") {
                $0.assemblyItems = [.group(range), .group(range, id: "saved-repeat")]
            })
            let now = try await history(session, bridge)
            let result = try await comparison(session, bridge, index: before.index, token: now.token)
            let changes = try XCTUnwrap(result["changes"] as? [[String: Any]])
            let added = try XCTUnwrap(changes.first { $0["kind"] as? String == "added" })
            let edited = try XCTUnwrap(added["after"] as? [String: Any])
            XCTAssertEqual(edited["document_id"] as? String, "saved-repeat")
            let occurrence = try XCTUnwrap(edited["occurrence_id"] as? Int)
            let state = try await bridge.perform(tool: "project_editor_state_read", arguments: ["project_handle": session.mcpHandle])
            let rows = try XCTUnwrap(state["occurrences"] as? [[String: Any]])
            XCTAssertEqual(occurrence, rows.last?["index"] as? Int)
            let frame = try XCTUnwrap(media.frames.dropFirst().first?.time)
            let split = try await bridge.perform(tool: "timeline_item_split", arguments: [
                "project_handle": session.mcpHandle, "expected_revision": session.mcpRevision,
                "operation_id": UUID().uuidString, "occurrence": occurrence, "space": "group", "time": frame.description
            ])
            XCTAssertEqual(split["left"] as? Int, occurrence)
            XCTAssertEqual(session.multicam.ranges.count, 3)
        }
    }
}
