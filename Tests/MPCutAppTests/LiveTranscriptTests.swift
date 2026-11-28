import AppKit
import AVFoundation
import MPCutCore
import XCTest
@testable import MPCutApp

final class LiveTranscriptTests: XCTestCase {
    func testQueuedExcerptSavesOnlyItsOwnRebasedMediaEvidence() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let location = directory.appendingPathComponent("Interview.cut")
        let destination = directory.appendingPathComponent("Quote.cut")
        let take = directory.appendingPathComponent("moved.wav")
        let project = CutProject.sequence([.init(id: "quote", file: take.path, from: .zero, to: .init(numerator: 1))])
        var offline = ProjectMediaSnapshot.Entry(path: take.path)
        offline.ignored = true
        let snapshot = ProjectMediaSnapshot(entries: [offline, .init(path: directory.appendingPathComponent("other.wav").path)])
        let excerpt = TranscriptQueueExcerpt(name: "Quote", project: project, location: location, mediaSnapshot: snapshot)
        try excerpt.save(to: destination)

        let archive = try CutProject.loadDocument(from: destination, limit: 1)
        XCTAssertEqual(archive.project.sequenceClips?.first?.file, "moved.wav")
        XCTAssertEqual(archive.mediaSnapshot.entries.map(\.path), ["moved.wav"])
        XCTAssertEqual(archive.mediaSnapshot.entries.first?.ignored, true)
    }

    func testMulticamTranscriptFollowUsesTheVisiblePlaybackClock() {
        func t(_ seconds: Int64) -> RationalTime { .init(numerator: seconds) }
        func range(_ from: Int64, _ to: Int64) -> MulticamRange { .init(from: t(from), to: t(to)) }
        let groupPreview = MulticamInterval(group: range(2, 10), output: range(0, 8),
                                            angle: "wide", audio: nil, assemblyIndex: 0)
        let assemblyPreview = MulticamInterval(group: range(5, 8), output: range(4, 7),
                                               angle: "wide", audio: nil, assemblyIndex: 2)
        let still = StillAssemblyItem.still(.init(id: "insert", assetID: "card", duration: t(2), cadence: t(1)))
        func resolve(_ output: Int64, space: TranscriptSpace, assembly: Bool,
                     interval: MulticamInterval?, items: [StillAssemblyItem] = [.group(range(8, 10)), still, .group(range(5, 8))])
            -> MulticamTranscriptPlaybackPosition? {
            MulticamTranscriptPlaybackPosition.resolve(output: t(output), readerSpace: space, assemblyPreview: assembly,
                interval: interval, assemblyItems: items,
                assemblyStart: { [t(0), t(2), t(4)][$0] })
        }
        XCTAssertEqual(resolve(5, space: .currentCut, assembly: false, interval: groupPreview),
                       .init(time: t(6), space: .currentCut))
        XCTAssertEqual(resolve(5, space: .group, assembly: true, interval: assemblyPreview),
                       .init(time: t(6), space: .group))
        XCTAssertEqual(resolve(5, space: .source, assembly: true, interval: assemblyPreview),
                       .init(time: t(5), space: .currentCut))
        XCTAssertNil(resolve(3, space: .group, assembly: true, interval: nil))
        XCTAssertNil(resolve(7, space: .group, assembly: true, interval: assemblyPreview))
        XCTAssertNil(resolve(0, space: .currentCut, assembly: false, interval: groupPreview))
        XCTAssertNil(resolve(5, space: .currentCut, assembly: false, interval: groupPreview,
                             items: [.group(range(6, 8)), still, .group(range(5, 8))]))
    }

    func testTranscriptSourceFollowFindsOverlappingWordWithinTheReaderFilter() throws {
        func t(_ seconds: Int64) -> RationalTime { .init(numerator: seconds) }
        let track = TranscriptTrack(id: "mic", name: "Mic", streamIndex: 1)
        let document = TranscriptDocument(clock: .presentation, tracks: [track],
                                          speakers: [.init(id: "first", name: "First"), .init(id: "second", name: "Second")],
                                          words: [
            .init(id: "long", text: "Long", start: t(1), end: t(4), speakerID: "first",
                  observations: [.init(trackID: track.id, start: t(1), end: t(4), evidence: .recognized)]),
            .init(id: "short", text: "Short", start: t(2), end: t(3), speakerID: "second",
                  observations: [.init(trackID: track.id, start: t(2), end: t(3), evidence: .recognized)])
        ])
        let digest = String(repeating: "a", count: 64)
        let attachment = TranscriptAttachment(id: "dialogue",
            asset: .init(sha256: digest),
            bindings: [.init(trackID: track.id, file: "recording.mov", streamIndex: 1)])
        let project = CutProject.sequence([.init(id: "clip", file: "recording.mov", from: .zero, to: t(5))])
        let index = try TranscriptIndex(document: document, attachment: attachment, project: project)
        for space in [TranscriptSpace.currentCut, .source] {
            let scoped = TranscriptPaneWordList(index.readAll(space: space).filter { $0.wordID == "long" })
            func active(_ time: Int64, scoped: TranscriptPaneWordList? = nil) -> [Int] {
                index.activePanePositions(at: t(time), playbackSpace: .currentCut, readerSpace: space, scoped: scoped)
            }
            XCTAssertEqual(active(1), [0])
            XCTAssertEqual(active(2), [1, 0])
            XCTAssertEqual(active(2, scoped: scoped), [0])
            XCTAssertEqual(active(3), [0])
            XCTAssertEqual(active(4), [])
        }
    }

    func testPlaybackShowsBothWordsWhenTheAlignerAssignedOneSampleToTheFirst() throws {
        func t(_ samples: Int64) -> RationalTime { .init(numerator: samples, denominator: 16_000) }
        let track = TranscriptTrack(id: "mic", name: "Mic")
        let document = TranscriptDocument(clock: .presentation, tracks: [track], words: [
            .init(id: "a", text: "a", start: t(0), end: t(1), utteranceID: "phrase"),
            .init(id: "lot", text: "lot", start: t(0), end: t(3840), utteranceID: "phrase")
        ])
        let index = try TranscriptIndex(document: document)
        func words(_ samples: Int64) -> [String] {
            index.activeWords(at: t(samples), space: .source).map(\.wordID)
        }
        XCTAssertEqual(words(0), ["a"])
        XCTAssertEqual(words(640), ["a"])
        XCTAssertEqual(words(1280), ["lot"])
        XCTAssertEqual(words(3840), [])
        XCTAssertEqual(index.locate(wordID: "a", space: .source).first?.range.to, t(1))
    }

    func testReaderRestoresOnlyUnambiguousOccurrencesAfterAssemblyEdit() throws {
        func range(_ from: Int64, _ to: Int64) -> MulticamRange {
            .init(from: .init(numerator: from), to: .init(numerator: to))
        }
        let track = TranscriptTrack(id: "lav", name: "Lav", sourceID: "lav", streamIndex: 0)
        let document = TranscriptDocument(clock: .session, tracks: [track], words: [
            .init(id: "word", text: "hello", start: .init(numerator: 2), end: .init(numerator: 3),
                  observations: [.init(trackID: track.id, start: .init(numerator: 2),
                                       end: .init(numerator: 3), evidence: .recognized)])
        ])
        func index(_ assembly: [MulticamRange], revision: Int) throws -> TranscriptIndex {
            let project = MulticamProject(referenceAngle: "wide", range: range(0, 8),
                                          angles: [.init(id: "wide", file: "camera.mov")],
                                          audioSources: [.init(id: "lav", file: "lav.wav")],
                                          audio: .fixed(.init(source: "lav", stream: 0)),
                                          switches: [.init(at: .zero, angle: "wide")], assembly: assembly)
            return try TranscriptIndex(document: document, project: .multicam(project), timelineRevision: revision)
        }
        let initial = try index([range(0, 8)], revision: 1)
        let word = try XCTUnwrap(initial.locate(wordID: "word", space: .currentCut).first)
        let moved = try index([range(4, 8), range(0, 4)], revision: 2)
        let restored = try XCTUnwrap(moved.revalidatedPaneWord(word, in: .currentCut, after: initial))
        XCTAssertEqual(restored.timelineRevision, 2)
        XCTAssertEqual(restored.range, range(6, 7))
        let repeated = try index([range(0, 4), range(0, 4)], revision: 3)
        XCTAssertEqual(repeated.locate(wordID: "word", space: .currentCut).count, 2)
        XCTAssertNil(repeated.revalidatedPaneWord(word, in: .currentCut, after: initial))
        let removed = try index([range(4, 8)], revision: 4)
        XCTAssertNil(removed.revalidatedPaneWord(word, in: .currentCut, after: initial))
    }

    @MainActor
    func testMulticamMediaIndexUpgradeChangesTranscriptRevisionWithoutTimelineEdit() throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "ProRes-2997", withExtension: "mov", subdirectory: "Fixtures"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = CutEngine(useSidecar: false)
        let camera = try engine.inspectMulticamSource(fixture)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let recording = directory.appendingPathComponent("Alt.mov")
        try FileManager.default.copyItem(at: fixture, to: recording)
        let partial = try engine.inspectForPreview(recording)
        let full = try engine.inspectMulticamSource(recording)
        let model = MulticamEditorModel(preferences: EditorPreferences(),
                                       draft: ProjectDraft(directory: directory.appendingPathComponent("Drafts")))
        defer { model.reset() }
        model.useAnalysisSidecars = false
        model.confirmSetup(drafts: [.init(source: .init(id: "wide", file: fixture.path), media: camera),
                                    .init(source: .init(id: "alt", file: recording.path), media: partial)],
                           opening: "wide", audio: .none)
        XCTAssertEqual(model.media["alt"]?.hasFullEditIndex, false)
        let mediaRevision = model.transcriptMediaRevision
        let timelineRevision = model.mcpRevision
        model.cacheIndexedSource(full)
        model.reconcileSourceLoads()
        XCTAssertEqual(model.media["alt"]?.hasFullEditIndex, true)
        XCTAssertEqual(model.transcriptMediaRevision, mediaRevision + 1)
        XCTAssertEqual(model.mcpRevision, timelineRevision)
    }

    @MainActor
    func testSavedJobsWithIdenticalSessionFingerprintsUseTheAttachmentsOrigin() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Recording.wav")
        try writeSourceAudio(to: source)
        var store = TranscriptJobStore(directory: directory.appendingPathComponent("Jobs"))
        store.stagesAudioForStandaloneProvider = false
        var original = try store.prepare(media: source, documentID: source.path)
        var replacement = original
        replacement.id = UUID()
        original.attached = true
        replacement.attached = true
        let fingerprint = try XCTUnwrap(replacement.sessions.first?.fingerprint)
        let result = TranscriptDocument(clock: .session, jobID: replacement.id.uuidString, fingerprint: fingerprint)
        let asset = try TranscriptStore.put(result)
        let attachment = TranscriptAttachment(id: "recording", asset: asset, bindings: [], fingerprint: fingerprint)
        let session = ProjectSession(id: UUID(), preferences: EditorPreferences())
        defer { session.end() }
        try session.editor.setTranscriptState(.init(attachments: [attachment]))

        XCTAssertFalse(session.transcript.isAttached(original))
        XCTAssertTrue(session.transcript.isAttached(replacement))
    }

    @MainActor
    func testImportNamingAnAttachmentReplacesItsResultAndKeepsItsBinding() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Audio.wav")
        try writeSourceAudio(to: source)
        let captions = directory.appendingPathComponent("Dialogue.srt")
        try Data("1\n00:00:00,030 --> 00:00:00,060\nA sample line\n".utf8).write(to: captions)
        let preferences = EditorPreferences()
        preferences.useAnalysisSidecars = false
        let session = ProjectSession(id: UUID(), preferences: preferences)
        let editor = session.editor
        defer { editor.endSession() }
        editor.importFiles([source])
        let deadline = ContinuousClock.now + .seconds(10)
        while !editor.canEdit, editor.alert == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(editor.canEdit, editor.alert?.message ?? editor.statusMessage)

        let controller = session.transcript
        let first = try controller.importTranscript(captions, format: .srt)
        let path = try XCTUnwrap(editor.sequenceClips.first?.file)
        let stream = try XCTUnwrap(editor.transcriptMedia[path]?.streams.first(where: { $0.kind == "audio" }))
        let binding = TranscriptBinding(trackID: "source", file: path, streamIndex: stream.index)
        try controller.bind(attachmentID: first.id, bindings: [binding], origin: .init(numerator: 1, denominator: 100))
        let bound = try XCTUnwrap(controller.state.attachments.first)

        // A corrected caption file supersedes the result under the same attachment.
        try Data("""
        1
        00:00:00,030 --> 00:00:00,060
        A corrected line

        2
        00:00:00,120 --> 00:00:00,150
        Another line

        """.utf8).write(to: captions, options: .atomic)
        let replaced = try controller.importTranscript(captions, format: .srt, replacing: first.id)
        XCTAssertEqual(controller.state.attachments.count, 1)
        XCTAssertEqual(replaced.id, first.id)
        XCTAssertNotEqual(replaced.resultID, first.resultID)
        XCTAssertEqual(replaced.bindings, bound.bindings)
        XCTAssertEqual(replaced.importOrigin, .init(numerator: 1, denominator: 100))
        XCTAssertEqual(try controller.index().search("a corrected line", space: .currentCut).total, 1)
        XCTAssertEqual(try controller.index().search("a sample line", space: .currentCut).total, 0)

        // Without a named attachment an import still adds one, and an unknown name is refused.
        let second = try controller.importTranscript(captions, format: .srt)
        XCTAssertEqual(controller.state.attachments.count, 2)
        try controller.bind(attachmentID: second.id, bindings: [binding], origin: .zero)
        let word = try XCTUnwrap(controller.index(attachmentID: second.id).search("a corrected line", space: .currentCut).items.first?.words.first)
        let registry = ProjectSessions(preferences: preferences)
        let request: [String: Any] = ["selection": ["first_word_id": word.wordID, "first_occurrence_id": word.id]]
        let resolved = try await registry.mcpTranscript(tool: "transcript_editor_selection_resolve", arguments: request,
                                                        session: session, checkAccess: {})
        let selection = resolved?["selection"] as? [String: Any]
        XCTAssertEqual(selection?["attachment_id"] as? String, second.id)
        let args: [String: Any] = ["attachment_id": second.id, "limit": 2]
        let read = try await registry.mcpTranscript(tool: "transcript_editor_words_read", arguments: args,
                                                    session: session, checkAccess: {})
        let row = try XCTUnwrap((read?["items"] as? [[String: Any]])?.first)
        XCTAssertNil(read?["id_map"])
        let compactArgs = args.merging(["compact_ids": true]) { _, new in new }
        let compact = try await registry.mcpTranscript(tool: "transcript_editor_words_read", arguments: compactArgs,
                                                       session: session, checkAccess: {})
        XCTAssertNil(compact?["id_map"])
        let explicitRow = try XCTUnwrap((compact?["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(explicitRow["id"] as? String, row["id"] as? String)
        let mapped = try await registry.mcpTranscript(tool: "transcript_editor_words_read",
                                                      arguments: compactArgs.merging(["include_id_map": true]) { _, new in new },
                                                      session: session, checkAccess: {})
        let handle = try XCTUnwrap(row["id"] as? String)
        XCTAssertEqual((mapped?["id_map"] as? [String: String])?[handle], word.id)
        let canonical = try await registry.mcpTranscript(tool: "transcript_editor_words_read",
                                                         arguments: args.merging(["compact_ids": false]) { _, new in new },
                                                         session: session, checkAccess: {})
        let canonicalRow = try XCTUnwrap((canonical?["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(canonicalRow["id"] as? String, word.id)
        let compactRows = try XCTUnwrap(read?["items"])
        let canonicalRows = try XCTUnwrap(canonical?["items"])
        let compactBytes = try JSONSerialization.data(withJSONObject: compactRows).count
        let canonicalBytes = try JSONSerialization.data(withJSONObject: canonicalRows).count
        XCTAssertGreaterThan(canonicalBytes - compactBytes, 100)
        let anotherPage = try await registry.mcpTranscript(tool: "transcript_editor_words_read",
                                                           arguments: args.merging(["offset": 1]) { _, new in new },
                                                           session: session, checkAccess: {})
        let another = try XCTUnwrap((anotherPage?["items"] as? [[String: Any]])?.first)
        XCTAssertNotEqual(another["id"] as? String, row["id"] as? String)
        let handleSelection = ["first_word_id": handle, "last_word_id": try XCTUnwrap(another["id"] as? String)]
        let handleEdit: [String: Any] = ["action": "queue", "selections": [handleSelection], "boundary_policy": "exact"]
        let handlePlan = try await registry.mcpTranscript(tool: "transcript_editor_edit_plan", arguments: ["edit": handleEdit],
                                                          session: session, checkAccess: {})
        let handleEndpoints = try XCTUnwrap((handlePlan?["selections"] as? [[String: Any]])?.first)
        XCTAssertEqual(handleEndpoints["attachment_id"] as? String, second.id)
        XCTAssertEqual((handleEndpoints["first"] as? [String: Any])?["id"] as? String, word.id)
        let lastCanonicalRow = try XCTUnwrap((canonical?["items"] as? [[String: Any]])?.last)
        XCTAssertEqual((handleEndpoints["last"] as? [String: Any])?["id"] as? String, lastCanonicalRow["id"] as? String)
        let address: [String: Any] = ["first_word_id": try XCTUnwrap(row["word_id"]),
                                      "first_occurrence_id": try XCTUnwrap(row["id"])]
        let edit: [String: Any] = ["action": "queue", "selections": [address], "boundary_policy": "exact"]
        let plan = try await registry.mcpTranscript(tool: "transcript_editor_edit_plan", arguments: ["edit": edit],
                                                    session: session, checkAccess: {})
        XCTAssertEqual(plan?["result_id"] as? String, second.resultID)
        let selections = plan?["selections"] as? [[String: Any]]
        XCTAssertEqual(selections?.first?["attachment_id"] as? String, second.id)
        do {
            _ = try await registry.mcpTranscript(tool: "transcript_editor_edit_plan",
                                                 arguments: ["edit": edit, "attachment_id": first.id],
                                                 session: session, checkAccess: {})
            XCTFail("A plan must reject a selection outside the pinned attachment.")
        } catch let error as MCPCommandError {
            XCTAssertEqual(error.code, "stale_transcript_plan")
        }
        let sourceWords = try controller.index(attachmentID: second.id).readAll(space: .source,
                                                                                filter: .init(includeInferred: true))
        XCTAssertEqual(sourceWords.count, 2)
        let endpoints = (try XCTUnwrap(sourceWords.first), try XCTUnwrap(sourceWords.last))
        let padding = RationalTime(numerator: 1, denominator: 100)
        let gap = TranscriptWordSelection(firstWordID: endpoints.0.wordID, lastWordID: endpoints.1.wordID, space: .source,
                                           firstOccurrenceID: endpoints.0.id, lastOccurrenceID: endpoints.1.id, kind: .gap,
                                           leadingPadding: padding, trailingPadding: padding)
        let marked = try controller.mark(gap)
        XCTAssertEqual(editor.markIn, marked.range.from.seconds)
        XCTAssertEqual(editor.markOut, marked.range.to.seconds)
        var pinned = request
        pinned["attachment_id"] = first.id
        do {
            _ = try await registry.mcpTranscript(tool: "transcript_editor_selection_mark", arguments: pinned,
                                                 session: session, checkAccess: {})
            XCTFail("An occurrence from a different attachment must not set timeline marks.")
        } catch let error as MCPCommandError {
            XCTAssertEqual(error.code, "stale_transcript_plan")
        }
        XCTAssertThrowsError(try controller.importTranscript(captions, format: .srt, replacing: "missing"))
        // A directory or device is refused before anything reads it.
        XCTAssertThrowsError(try controller.importTranscript(directory, format: .srt)) {
            XCTAssertEqual(($0 as? CutError)?.code, "invalid_transcript")
        }
        try controller.detach(attachmentID: second.id)
        do {
            _ = try await registry.mcpTranscript(tool: "transcript_editor_edit_plan", arguments: ["edit": handleEdit],
                                                 session: session, checkAccess: {})
            XCTFail("Changing the attached transcripts must invalidate earlier read handles.")
        } catch let error as MCPCommandError {
            XCTAssertEqual(error.code, "stale_transcript_handle")
            XCTAssertTrue(error.message.contains("Search again"))
        }
    }

    @MainActor
    func testMCPJoinChecksSplitWordsAndSpeakerRenameThroughPublishedTools() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Speech.wav")
        try writeSourceAudio(to: source)
        let preferences = EditorPreferences()
        preferences.useAnalysisSidecars = false
        let sessions = ProjectSessions(preferences: preferences)
        let session = sessions.session(for: nil)
        let editor = session.editor
        defer { editor.endSession() }
        editor.importFiles([source])
        let deadline = ContinuousClock.now + .seconds(10)
        while !editor.canEdit, editor.alert == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(editor.canEdit)
        let start = RationalTime(numerator: 1, denominator: 20)
        let end = RationalTime(numerator: 1, denominator: 5)
        let track = TranscriptTrack(id: "mic", name: "Mic", streamIndex: 0)
        let document = TranscriptDocument(clock: .presentation, tracks: [track], speakers: [.init(id: "a", name: "Speaker A")],
            words: [.init(id: "hello", text: "Hello", start: start, end: end, speakerID: "a",
                          observations: [.init(trackID: track.id, start: start, end: end, evidence: .recognized)])])
        let url = directory.appendingPathComponent("Speech.json")
        try TranscriptCodec.encodeStored(document).write(to: url)
        let attachment = try session.transcript.importTranscript(url, format: .json, bindings: [
            .init(trackID: track.id, file: try XCTUnwrap(editor.sequenceClips.first?.file), streamIndex: 0)
        ])
        let schemas = try MCPSchemas.loaded.get()
        func call(_ tool: String, _ fields: [String: Any] = [:]) async throws -> [String: Any] {
            let args = fields.merging(["project_handle": session.mcpHandle]) { a, _ in a }
            _ = try schemas.validate(tool: tool, arguments: args)
            return try await sessions.handleMCPCommand(tool: tool, arguments: args, session: session, checkAccess: {})
        }
        do {
            _ = try await call("scenes_editor_boundaries_list")
            XCTFail("Missing scene selector should return an actionable error")
        } catch let error as MCPCommandError {
            XCTAssertEqual(error.code, "invalid_arguments")
            XCTAssertEqual(error.localizedDescription, "Supply source_id or clip_id.")
        }
        let rename = try await call("transcript_editor_speaker_rename", [
            "speaker_id": "a", "name": "Host", "expected_revision": session.mcpRevision,
            "expected_transcript_revision": Int(session.transcript.state.revision), "result_id": attachment.resultID,
            "operation_id": UUID().uuidString
        ])
        XCTAssertEqual(rename["name"] as? String, "Host")
        XCTAssertEqual(try session.transcript.index().speakers.first?.name, "Host")
        editor.snapTarget = .off
        let split = try await call("timeline_item_split", ["space": "sequence", "time": "1/10",
            "expected_revision": session.mcpRevision, "operation_id": UUID().uuidString])
        let boundary = try XCTUnwrap(split["sequence_time"] as? String)
        let history = editor.historyCursor
        let contiguous = try await call("timeline_editor_join_check", ["time": boundary])
        XCTAssertEqual(contiguous["assessment"] as? String, "no_clipped_word")
        XCTAssertEqual(editor.historyCursor, history)
        _ = try await call("sequence_range_edit", ["action": "delete_range", "from": boundary, "to": "3/20",
            "expected_revision": session.mcpRevision, "operation_id": UUID().uuidString])
        let checked = try await call("timeline_editor_join_check", ["time": boundary])
        XCTAssertEqual(checked["assessment"] as? String, "clipped_word")
        let words = try XCTUnwrap(checked["clipped_words"] as? [[String: Any]])
        XCTAssertEqual(Set(words.compactMap { $0["side"] as? String }), ["incoming", "outgoing"])
    }

    @MainActor
    func testImportedCueEditsUseNativeUndoAndRejectReboundPlan() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Audio.wav")
        try writeSourceAudio(to: source)
        let captions = directory.appendingPathComponent("Dialogue.srt")
        try Data("1\n00:00:00,030 --> 00:00:00,060\nA sample line\n".utf8).write(to: captions)
        let preferences = EditorPreferences()
        preferences.useAnalysisSidecars = false
        preferences.historyLimit = 10
        let session = ProjectSession(id: UUID(), preferences: preferences)
        let editor = session.editor
        defer { editor.endSession() }
        editor.importFiles([source])
        let deadline = ContinuousClock.now + .seconds(10)
        while !editor.canEdit, editor.alert == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(editor.canEdit, editor.alert?.message ?? editor.statusMessage)

        let controller = session.transcript
        let timeline = controller.timelineRevision
        let history = editor.historyCursor
        let originalClips = editor.sequenceClips
        let attachment = try controller.importTranscript(captions, format: .srt)
        let path = try XCTUnwrap(editor.sequenceClips.first?.file)
        let media = try XCTUnwrap(editor.transcriptMedia[path])
        let stream = try XCTUnwrap(media.streams.first(where: { $0.kind == "audio" }))
        let binding = TranscriptBinding(trackID: "source", file: path, streamIndex: stream.index)
        try controller.bind(attachmentID: attachment.id, bindings: [binding], origin: .zero)
        XCTAssertEqual(controller.timelineRevision, timeline)
        XCTAssertEqual(editor.historyCursor, history)

        let word = try XCTUnwrap(controller.index().search("a sample line", space: .currentCut).items.first?.words.first)
        let selection = TranscriptWordSelection(firstWordID: word.wordID, firstOccurrenceID: word.id)
        let marked = try controller.mark(selection)
        XCTAssertEqual(editor.markIn, marked.range.from.seconds)
        XCTAssertEqual(editor.markOut, marked.range.to.seconds)
        let old = try controller.plan(.init(action: .delete, selections: [selection], boundaryPolicy: .exact))
        try controller.bind(attachmentID: attachment.id, bindings: [binding], origin: .init(numerator: 1, denominator: 1000))
        XCTAssertThrowsError(try controller.apply(old)) {
            XCTAssertEqual(($0 as? CutError)?.code, "stale_transcript_plan")
        }
        XCTAssertEqual(editor.historyCursor, history)
        let queue = try controller.plan(.init(action: .queue, selections: [selection], boundaryPolicy: .exact))
        let queueID = try controller.queue(queue, name: "Quote")
        let queued = try XCTUnwrap(editor.queuedRanges.first)
        XCTAssertEqual(queued.name, "Quote")
        XCTAssertEqual(queued.stillProject?.sequenceClips, queue.snapshot.sequenceClips)

        let reviewed = try controller.plan(.init(action: .delete, selections: [selection], boundaryPolicy: .exact))
        let applied = try controller.apply(reviewed)
        XCTAssertEqual(editor.historyCursor, history + 1)
        XCTAssertEqual(editor.sequenceClips, applied.project.sequenceClips)
        XCTAssertEqual(editor.queuedRanges.first?.stillProject?.sequenceClips, queue.snapshot.sequenceClips)
        editor.undo()
        XCTAssertEqual(editor.historyCursor, history)
        XCTAssertEqual(editor.sequenceClips, originalClips)
        XCTAssertEqual(controller.state.attachments.first?.importOrigin, .init(numerator: 1, denominator: 1000))

        try controller.detach(attachmentID: attachment.id)
        let projectURL = directory.appendingPathComponent("Reopened.cut")
        try editor.writeProject(to: projectURL)
        let excerptURL = directory.appendingPathComponent("Quote.cut")
        let save = try controller.prepareExcerptSave(queueID, to: excerptURL)
        try save()
        let reopened = try CutProject.load(from: excerptURL)
        XCTAssertEqual(reopened.sequenceClips?.map { MulticamRange(from: $0.from, to: $0.to) },
                       queue.snapshot.sequenceClips?.map { MulticamRange(from: $0.from, to: $0.to) })
        let transcript = try XCTUnwrap(reopened.transcripts.attachments.first)
        XCTAssertNoThrow(try TranscriptStore.read(transcript.asset, relativeTo: excerptURL))
    }

    @MainActor
    func testStagedImportPreservesReviewedDocumentWhenImportFileChanges() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Audio.wav")
        try writeSourceAudio(to: source)
        let clips = [CutSequenceClip(id: UUID().uuidString, file: source.path, from: .zero, to: .init(numerator: 1, denominator: 5))]
        let projectURL = directory.appendingPathComponent("Review.cut")
        try CutProject.sequence(clips).save(to: projectURL)
        let preferences = EditorPreferences()
        preferences.useAnalysisSidecars = false
        let session = ProjectSession(id: UUID(), preferences: preferences)
        let editor = session.editor
        defer { editor.endSession() }
        try editor.openProject(clips, at: projectURL)
        let deadline = ContinuousClock.now + .seconds(10)
        while !editor.canEdit, editor.alert == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(editor.canEdit, editor.alert?.message ?? editor.statusMessage)
        XCTAssertEqual(editor.projectURL, projectURL)

        let controller = session.transcript
        let path = try XCTUnwrap(editor.sequenceClips.first?.file)
        let media = try XCTUnwrap(editor.transcriptMedia[path])
        let stream = try XCTUnwrap(media.streams.first(where: { $0.kind == "audio" }))
        let binding = TranscriptBinding(trackID: "source", file: path, streamIndex: stream.index)
        let captions = directory.appendingPathComponent("Dialogue.srt")
        try Data("1\n00:00:00,030 --> 00:00:00,060\nA sample line\n".utf8).write(to: captions)

        // The binding sheet reviews the one decoded value even if the input file is replaced.
        let reviewedDocument = try TranscriptCodec.decode(Data(contentsOf: captions), format: .srt)
        try Data("1\n00:00:00,030 --> 00:00:00,060\nReplacement file\n".utf8).write(to: captions, options: .atomic)
        let reviewedAttachment = try await controller.attachImportedTranscript(reviewedDocument, bindings: [binding], origin: .zero)
        let reviewedIndex = try await controller.indexedTranscript(attachmentID: reviewedAttachment.id)
        XCTAssertEqual(reviewedIndex.search("a sample line", space: .currentCut).total, 1)
        XCTAssertEqual(reviewedIndex.search("replacement file", space: .currentCut).total, 0)
        XCTAssertEqual(try controller.document(attachmentID: reviewedAttachment.id), reviewedDocument)
        try FileManager.default.removeItem(at: captions)
        let restored = try await controller.indexedTranscript(attachmentID: reviewedAttachment.id)
        XCTAssertEqual(restored.search("a sample line", space: .currentCut).total, 1)
    }

    private func writeSourceAudio(to url: URL) throws {
        let audio = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false
        ], commonFormat: .pcmFormatInt16, interleaved: false)
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 12_000))
        samples.frameLength = samples.frameCapacity
        let channel = try XCTUnwrap(samples.int16ChannelData?[0])
        for index in 0..<Int(samples.frameLength) {
            channel[index] = Int16(index % 400 - 200)
        }
        try audio.write(from: samples)
    }
}
