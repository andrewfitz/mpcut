import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import MPCutCore

private struct TranscriptSessionKey: EnvironmentKey {
    static let defaultValue: ProjectSession? = nil
}

extension EnvironmentValues {
    var transcriptSession: ProjectSession? {
        get { self[TranscriptSessionKey.self] }
        set { self[TranscriptSessionKey.self] = newValue }
    }
}

private let transcriptMatchBatchSize = 160

/// Counts reader work so tests can hold the pane to its budget while the playhead moves.
@MainActor
enum TranscriptPaneProbe {
    static var initializations = 0
    static var bodyEvaluations = 0
    static var lineConfigurations = 0
    static var status = ""
}

@MainActor
private final class TranscriptPaneObservation: ObservableObject {
    private struct Key: Equatable {
        let generation: UUID
        let mode: UUID
        let revision: Int
        let transcriptRevision: UInt64
        let mediaRevision: UInt64?
        let assemblyPreview: Bool
        let document: URL?
    }

    private var changes: AnyCancellable?

    init(session: ProjectSession) {
        changes = Publishers.Merge3(session.editor.objectWillChange, session.multicam.objectWillChange, session.objectWillChange)
            .receive(on: DispatchQueue.main)
            .map { [weak session] _ -> Key? in
                guard let session else { return nil }
                let multicam = session.isMulticam
                return Key(generation: multicam ? session.multicam.mcpGeneration : session.editor.mcpGeneration,
                           mode: session.mcpModeGeneration, revision: session.mcpRevision,
                           transcriptRevision: session.transcript.state.revision,
                           mediaRevision: multicam ? session.multicam.transcriptMediaRevision : nil,
                           assemblyPreview: multicam && session.multicam.assemblyPreview,
                           document: multicam ? session.multicam.projectURL : session.editor.projectURL)
            }
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

private struct TranscriptTimeSelection {
    let first: TranscriptOccurrence
    let last: TranscriptOccurrence
}

@MainActor
struct TranscriptPane: View {
    let session: ProjectSession
    @State private var suggestedAnglesData: Data
    @ObservedObject private var readerPresentation: TranscriptReaderPresentation
    @ObservedObject private var basket: TranscriptPaneBasket
    @ObservedObject private var controller: LiveTranscriptController
    @StateObject private var modelObservation: TranscriptPaneObservation
    private var editor: EditorModel { session.editor }
    private var multicam: MulticamEditorModel { session.multicam }
    @State private var index: TranscriptIndex?
    @State private var document: TranscriptDocument?
    @State private var attachmentID: String?
    @State private var pendingParticipantBinding: ParticipantSpeakerBinding?
    @State private var space = TranscriptSpace.currentCut
    @State private var searchText = ""
    @State private var query = ""
    @State private var speakerID: String?
    @State private var laneID: String?
    @State private var trackID: String?
    @State private var sourceID: String?
    @State private var file: String?
    @State private var clipID: String?
    @State private var assemblyIndex: Int?
    @State private var includeInferred = false
    @State private var filteredWords: TranscriptPaneWordList?
    @State private var offset = 0
    @State private var scrollRequest: TranscriptFlowScroll?
    @State private var pendingSheet: TranscriptPaneSheet?
    @State private var pendingSelection: (TranscriptSpace, TranscriptTimeSelection)?
    @State private var total = 0
    @State private var flowSource: TranscriptFlowSource?
    @State private var viewport = TranscriptFlowViewport()
    private var words: [TranscriptOccurrence] { flowSource?.words ?? [] }
    @State private var matches: [TranscriptMatch] = []
    @State private var matchNumber: Int?
    @State private var selectionStart: TranscriptOccurrence?
    @State private var selectionEnd: TranscriptOccurrence?
    @State private var activePositions: [Int] = []
    private var followPlayback: Bool { readerPresentation.followsPlayback }
    @State private var alert: String?
    @State private var sheet: TranscriptPaneSheet?
    @State private var detail: String?
    @State private var needsReconciliation = false
    @State private var status: String?
    @State private var loadingIndex = false
    @State private var loadedRevision: Revision?
    @State private var loadTask: Task<Void, Never>?
    @State private var clockTask: Task<Void, Never>?
    @State private var buildingClocks = false
    @State private var indexGeneration = 0
    @State private var restoring: TranscriptReaderPlace?
    @State private var queuedChoice: (word: TranscriptOccurrence, extending: Bool, seek: Bool)?
    @State private var searchTask: Task<Void, Never>?
    @State private var preparedSearch: PreparedSearch?
    @State private var importTask: Task<Void, Never>?
    @State private var contextPlayback: AnyCancellable?
    @FocusState private var searchFocused: Bool
    @FocusState private var dialogueFocused: Bool
    /// Settings → Transcripts → Reader text size, read when the pane is made.
    @State private var readerTextSize: CGFloat

    init(session: ProjectSession) {
        TranscriptPaneProbe.initializations += 1
        self.session = session
        _suggestedAnglesData = State(initialValue: session.editor.preferences.transcriptSuggestedAngles)
        _readerTextSize = State(initialValue: CGFloat(session.editor.preferences.readerTextSize))
        _readerPresentation = ObservedObject(wrappedValue: session.presentation.transcriptReader)
        _basket = ObservedObject(wrappedValue: session.transcriptBasket)
        _controller = ObservedObject(wrappedValue: session.transcript)
        _modelObservation = StateObject(wrappedValue: TranscriptPaneObservation(session: session))
        // A pane that was hidden opens where it was left.
        if let place = session.transcriptPaneMemory.place, place.owner == session.mcpHandle {
            _attachmentID = State(initialValue: place.selectedAttachmentID)
            _space = State(initialValue: place.scope.space)
            _speakerID = State(initialValue: place.scope.speaker)
            _laneID = State(initialValue: place.scope.lane)
            _sourceID = State(initialValue: place.scope.source)
            _file = State(initialValue: place.scope.file)
            _trackID = State(initialValue: place.scope.track)
            _assemblyIndex = State(initialValue: place.scope.assembly)
            _clipID = State(initialValue: place.scope.clip)
            _includeInferred = State(initialValue: place.scope.inferred)
            _searchText = State(initialValue: place.searchText)
            _query = State(initialValue: place.query)
            _restoring = State(initialValue: place)
        }
    }

    private var isMulticam: Bool { session.isMulticam }
    private var filter: TranscriptFilter {
        TranscriptFilter(speakerID: speakerID, sourceID: sourceID, trackID: trackID,
                         assemblyIndex: assemblyIndex, clipID: clipID, file: file, includeInferred: includeInferred, laneID: laneID)
    }

    private struct Revision: Equatable {
        let timeline: Int
        let transcript: UInt64
        let media: UInt64?
        let attachment: String?
        let resultID: String?
        let projectURL: URL?
        let owner: String
    }

    private struct PreparedSearch {
        let query: String
        let scope: BrowseScope
        let indexGeneration: Int
        let result: TranscriptIndex.PreparedSearch
    }

    private var revision: Revision {
        Revision(timeline: controller.timelineRevision, transcript: controller.state.revision,
                 media: isMulticam ? multicam.transcriptMediaRevision : nil,
                 attachment: selectedAttachment?.id, resultID: selectedAttachment?.resultID,
                 projectURL: isMulticam ? multicam.projectURL : editor.projectURL, owner: session.mcpHandle)
    }

    private var readerReady: Bool { !loadingIndex && !buildingClocks && loadedRevision == revision }

    /// The clocks the reader reads while it shows one. The index builds these and no others,
    /// so the usual reader, open on Current Cut, holds one clock and an edit rebuilds one.
    /// The other two also read Current Cut, for its coverage gaps and to seek in a sequence,
    /// and Source follows the playhead through whichever clock is playing.
    private func readerClocks(_ space: TranscriptSpace) -> Set<TranscriptSpace> {
        switch space {
        case .currentCut: [.currentCut]
        case .group: [.group, .currentCut]
        case .source: isMulticam ? Set(TranscriptSpace.allCases) : [.source, .currentCut]
        }
    }

    /// The reader keeps showing the revision it has while an edit to the same result is
    /// indexed. Dimming it for every trim makes the pane flash. Its words stay unusable
    /// for seeking and editing until the new revision replaces them.
    private var readerVisible: Bool { readerReady || (loadingIndex && index != nil) }

    private var hasFilter: Bool {
        laneID != nil || speakerID != nil || sourceID != nil || file != nil || trackID != nil || assemblyIndex != nil || clipID != nil
    }

    struct BrowseScope: Equatable {
        let space: TranscriptSpace
        let speaker: String?
        let source: String?
        let file: String?
        let track: String?
        let assembly: Int?
        let clip: String?
        let inferred: Bool
        var lane: String? = nil
    }

    private var browseScope: BrowseScope {
        BrowseScope(space: space, speaker: speakerID, source: sourceID, file: file,
                    track: trackID, assembly: assemblyIndex, clip: clipID, inferred: includeInferred, lane: laneID)
    }

    var body: some View {
        let _ = TranscriptPaneProbe.bodyEvaluations += 1
        let _ = TranscriptPaneProbe.status = resultsLabel
        VStack(spacing: 0) {
            header
                .onReceive(session.editor.preferences.$transcriptSuggestedAngles.dropFirst()) { suggestedAnglesData = $0 }
            if let detail {
                Label(detail, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.bottom, 6)
            }
            if needsReconciliation, let attachment = selectedAttachment, attachment.fingerprint != nil {
                HStack {
                    Spacer()
                    Button("Reconcile Transcript") { reconcileTranscript(attachment.id) }
                        .controlSize(.small)
                        .accessibilityIdentifier("transcript.reconcile")
                        .disabled(controller.activeJobID != nil || loadingIndex)
                }
                .padding(.horizontal, 10).padding(.bottom, 6)
            }
            jobStatus
            if index == nil, loadingIndex || importTask != nil {
                ProgressView(loadingIndex ? "Opening transcript…" : "Reading transcript…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if index == nil, controller.activeJobID != nil {
                activeTrackList
            } else if index == nil {
                emptyState
            } else {
                controls.disabled(!readerVisible)
                Divider()
                transcriptBody.disabled(!readerVisible)
                Divider()
                footer.disabled(!readerVisible)
            }
        }
        .background(.background)
        .onChange(of: controller.replacementSetup, initial: true) { _, request in
            guard let request else { return }
            controller.replacementSetup = nil
            showSetup(targets: request.targets, sourceRanges: request.sourceRanges)
        }
        .onChange(of: session.mcpHandle, initial: true) { previous, owner in
            basket.bind(to: owner)
            if previous != owner { pendingSelection = nil }
        }
        .onChange(of: revision, initial: true) { previous, next in
            if previous != next {
                stopContextPlayback()
                controller.closeSourceAudition()
            }
            if previous.attachment != next.attachment {
                speakerID = pendingParticipantBinding?.attachmentID == next.attachment ? pendingParticipantBinding?.speakerID : nil
                pendingParticipantBinding = nil
                laneID = nil
                trackID = nil
                sourceID = nil
                file = nil
                clipID = nil
                assemblyIndex = nil
            }
            reload()
        }
        .onChange(of: multicam.project?.mixLanes.map(\.id)) { _, lanes in
            if let laneID, lanes?.contains(laneID) != true { self.laneID = nil }
        }
        .onChange(of: browseScope, initial: false) { previous, next in
            if previous.space != next.space, next.space != .currentCut, assemblyIndex != nil || clipID != nil {
                assemblyIndex = nil
                clipID = nil
                return
            }
            // A click that waits for an edit to be indexed chose a word of the clock it was made in.
            if previous.space != next.space { queuedChoice = nil }
            showScope(next)
        }
        .onChange(of: followPlayback) { _, follows in
            if follows { followPlayhead(scrolling: true) }
            else { activePositions = [] }
        }
        .onReceive(editor.$playhead) { seconds in
            if !isMulticam, let time = timelineRationalTime(seconds) { follow(time) }
        }
        .onReceive(multicam.preview.$time) { output in
            if isMulticam { followMulticam(output) }
        }
        .onChange(of: multicam.assemblyPreview) { _, _ in
            if isMulticam { followPlayhead(scrolling: false) }
        }
        .onDisappear {
            session.transcriptPaneMemory.place = restoring ?? place()
            stopContextPlayback()
            controller.closeSourceAudition()
            loadTask?.cancel()
            clockTask?.cancel()
            searchTask?.cancel()
            searchTask = nil
            importTask?.cancel()
            importTask = nil
            session.presentation.transcriptKeyHandler = nil
        }
        .onAppear {
            if let binding = session.presentation.participantTranscriptFilter {
                restoring = nil
                if selectedAttachment?.id != binding.attachmentID {
                    pendingParticipantBinding = binding
                    attachmentID = binding.attachmentID
                }
                speakerID = binding.speakerID
                sourceID = nil
                file = nil
                laneID = nil
                trackID = nil
                clipID = nil
                assemblyIndex = nil
                query = ""
                searchText = ""
                session.presentation.participantTranscriptFilter = nil
            }
            session.presentation.transcriptKeyHandler = handleKey
        }
        .alert("Transcript", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK") { alert = nil }
        } message: {
            Text(alert ?? "")
        }
        .sheet(item: $sheet, onDismiss: {
            stopContextPlayback()
            controller.closeSourceAudition()
            if let pending = pendingSheet {
                pendingSheet = nil
                sheet = pending
            }
        }) { sheet in
            TranscriptPaneSheetView(sheet: sheet, dismiss: {
                stopContextPlayback()
                controller.closeSourceAudition()
                pendingSheet = nil
                self.sheet = nil
            })
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Transcript").font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 2)
            if controller.state.attachments.count > 1 {
                Picker("Transcript attachment", selection: Binding(
                    get: { selectedAttachment?.id }, set: { attachmentID = $0 }
                )) {
                    ForEach(controller.state.attachments, id: \.id) { attachment in
                        Text(attachmentLabel(attachment)).tag(Optional(attachment.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 140)
                .accessibilityIdentifier("transcript.attachment")
            }
            if !isMulticam { PanelDockToggle(preferences: session.editor.preferences) }
            if selectedAttachment != nil || controller.activeJobID != nil {
                PaneIconButton(title: "Import Transcript…", symbol: "square.and.arrow.down",
                               help: "Import Transcriberrr JSON, SubRip, or WebVTT", action: chooseImport)
                    .accessibilityIdentifier("transcript.import")
            }
            Menu {
                Button("Transcribe Audio…", action: showSetup)
                if markedRange != nil {
                    Button("Transcribe Marked Range…", action: showMarkedRangeSetup)
                }
                Button("Import Transcript…", action: chooseImport)
                Button("Transcription Jobs…", action: showJobs)
                if !basket.items.isEmpty { Button("Ordered Selects…", action: showOrderedSelects) }
                if !controller.state.authoring.isEmpty { Button("Named Selects and Corrections…", action: showAuthored) }
                if selectedAttachment != nil {
                    Divider()
                    if document != nil {
                        Button("Inspect Attachment…", action: showAttachment)
                        Button("Rebind Transcript…", action: showRebind)
                    }
                    Button("Export Captions…") { showExport(captions: true) }
                        .disabled(document == nil || loadedRevision != revision)
                    Button("Export Transcript…") { showExport() }
                    Button("Detach Transcript", role: .destructive, action: confirmDetach)
                }
            } label: {
                PaneMenuIcon(symbol: "ellipsis.circle")
                    .accessibilityLabel("Transcript Options")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Transcript Options")
            .help("Transcript options")
        }
        .padding(.leading, EditorMetrics.paneInset).padding(.trailing, EditorMetrics.paneInset - 6)
        .padding(.vertical, 7)
    }

    private var emptyState: some View {
        // The same centred invitation as the empty project window.
        ContentUnavailableView {
            Label(selectedAttachment == nil ? "Create a transcript" : "Transcript unavailable",
                  systemImage: selectedAttachment == nil ? "text.quote" : "exclamationmark.triangle")
        } description: {
            Text(selectedAttachment == nil ? "Transcribe the project audio or import an existing transcript."
                 : "This attachment’s transcript could not be read.")
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { emptyStateActions }
                VStack(spacing: 8) { emptyStateActions }.fixedSize()
            }
        }
        .padding(EditorMetrics.paneInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var emptyStateActions: some View {
        if selectedAttachment == nil {
            Button("Transcribe Audio…", action: showSetup)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("transcript.transcribe")
        }
        Button("Import Transcript…", action: chooseImport)
            .accessibilityIdentifier(selectedAttachment == nil ? "transcript.import" : "transcript.import.empty")
        if selectedAttachment != nil {
            Button("Transcribe Audio…", action: showSetup)
                .accessibilityIdentifier("transcript.transcribe")
        }
    }

    private var activeTrackList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(controller.job?.sessions.flatMap(\.tracks).filter(\.recognize) ?? []) { track in
                    let name = HStack {
                        Text(track.name).font(.callout.weight(.medium))
                        if let lane = controller.project.transcriptLane(for: track) {
                            TranscriptLaneChip(label: lane.label, colorSlot: lane.colorSlot)
                        }
                    }
                    let status = Text(track.message ?? trackStatus(track.state))
                        .font(.callout).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            name
                            Spacer(minLength: 0)
                            status
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            name.lineLimit(2).truncationMode(.middle)
                            status.fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .help(track.name)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    Divider()
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func trackStatus(_ state: TranscriptJobTrackState) -> String {
        switch state {
        case .pending: "Waiting for audio"
        case .staged: "Audio ready"
        case .cached: "Using saved transcript"
        case .recognized: "Complete"
        case .skipped: "Skipped"
        case .failed: "Failed"
        case .coverageOnly: "Camera coverage only"
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            Picker("Transcript clock", selection: $space) {
                Text("Source").tag(TranscriptSpace.source)
                if isMulticam { Text("Group").tag(TranscriptSpace.group) }
                Text("Current Cut").tag(TranscriptSpace.currentCut)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityIdentifier("transcript.space")
            HStack(spacing: 7) {
                iconButton("Find dialogue", symbol: "magnifyingglass", action: runSearch)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("transcript.search.submit")
                    .help("Find dialogue")
                TextField("Find dialogue", text: $searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityIdentifier("transcript.search")
                    .onSubmit { runSearch() }
                if !searchText.isEmpty {
                    iconButton("Clear search", symbol: "xmark.circle.fill") {
                        searchText = ""
                        runSearch()
                    }
                }
                Menu {
                    if let document {
                        Picker("Speaker", selection: $speakerID) {
                            Text("All Speakers").tag(nil as String?)
                            ForEach(index?.speakers ?? document.speakers, id: \.id) { speaker in
                                Text(speakerName(speaker.id)).tag(Optional(speaker.id))
                            }
                        }
                        if let lanes = multicam.project?.mixLanes, isMulticam, !lanes.isEmpty {
                            Picker("Lane", selection: $laneID) {
                                Text("All Lanes").tag(nil as String?)
                                ForEach(lanes, id: \.id) { lane in
                                    TranscriptLaneChip(label: lane.label, colorSlot: lane.colorSlot).tag(Optional(lane.id))
                                }
                            }
                        }
                        if isMulticam {
                            Picker("Source", selection: $sourceID) {
                                Text("All Sources").tag(nil as String?)
                                ForEach(Array(Set((selectedAttachment?.bindings ?? []).compactMap(\.sourceID))).sorted(), id: \.self) { source in
                                    Text(displaySource(source)).tag(Optional(source))
                                }
                            }
                        } else {
                            Picker("Source", selection: $file) {
                                Text("All Sources").tag(nil as String?)
                                ForEach(Array(Set((selectedAttachment?.bindings ?? []).compactMap(\.file))).sorted(), id: \.self) { source in
                                    Text(displaySource(source)).tag(Optional(source))
                                }
                            }
                        }
                        Picker("Track", selection: $trackID) {
                            Text("All Tracks").tag(nil as String?)
                            ForEach(document.tracks, id: \.id) { track in
                                HStack {
                                    Text(trackLabel(track))
                                    if let lane = controller.project.transcriptLane(for: track, attachment: selectedAttachment) {
                                        TranscriptLaneChip(label: lane.label, colorSlot: lane.colorSlot)
                                    }
                                }
                                .tag(Optional(track.id))
                            }
                        }
                        if isMulticam && space == .currentCut {
                            Picker("Occurrence", selection: $assemblyIndex) {
                                Text("All Occurrences").tag(nil as Int?)
                                ForEach(multicam.assemblyItems.indices, id: \.self) { index in
                                    Text("Occurrence \(index + 1)").tag(Optional(index))
                                }
                            }
                        }
                        if !isMulticam && space == .currentCut {
                            Picker("Occurrence", selection: $clipID) {
                                Text("All Occurrences").tag(nil as String?)
                                ForEach(Array(editor.sequenceClips.enumerated()), id: \.element.id) { entry in
                                    Text("Clip \(entry.offset + 1) · \(displaySource(entry.element.file))").tag(Optional(entry.element.id))
                                }
                            }
                        }
                        Toggle("Include Inferred Track Matches", isOn: $includeInferred)
                            .disabled(trackID == nil)
                    }
                } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .symbolVariant(hasFilter ? .fill : .none)
                        .accessibilityLabel("Filter Transcript")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Filter Transcript")
                .accessibilityIdentifier("transcript.filter")
                .help(hasFilter ? "Filter transcript (active)" : "Filter transcript")
            }
            .padding(.horizontal, 8).frame(minHeight: 30)
            .background(.quaternary.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: EditorMetrics.cornerRadius, style: .continuous))
        }
        .padding(.horizontal, EditorMetrics.paneInset).padding(.bottom, 10)
    }

    @ViewBuilder private var transcriptBody: some View {
        if let flowSource, !flowSource.words.isEmpty {
            let selection = flowSelection
            let active = activePositions
            let scroll = scrollRequest
            GeometryReader { geometry in
                TranscriptFlowReader(source: flowSource, viewport: viewport, active: active,
                                     selection: selection, scroll: scroll,
                                     choose: { word, extending, seek in
                    dialogueFocused = true
                    choose(word, extending: extending, seek: seek)
                }, contextSentence: selectSentence, contextSplit: splitSentence,
                contextMarkIn: { markTimelineBoundary(at: $0, isIn: true) },
                contextMarkOut: { markTimelineBoundary(at: $0, isIn: false) },
                inspect: showEvidence, describe: wordDescription, textSize: readerTextSize)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .focused($dialogueFocused)
            }
            .frame(minHeight: 70)
        } else if buildingClocks {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            emptyDialogue.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private var emptyDialogue: some View {
        let audioTracks = document?.tracks.filter { $0.coverage != .coverageOnly }.count ?? 0
        let needsBinding = (selectedAttachment?.bindings.count ?? 0) < audioTracks
            || index?.gaps.contains(where: { $0.reason == .changed || $0.reason == .unbound }) == true
        return VStack(spacing: 10) {
            Text(query.isEmpty ? "No Dialogue in This View" : "No Matches")
                .font(.headline)
            if query.isEmpty && needsBinding {
                Text("Choose an audio stream for the unbound transcript tracks.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { emptyDialogueActions(needsBinding: needsBinding) }
                VStack(spacing: 8) { emptyDialogueActions(needsBinding: needsBinding) }.fixedSize()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 28)
    }

    @ViewBuilder private func emptyDialogueActions(needsBinding: Bool) -> some View {
        if query.isEmpty && needsBinding {
            Button("Rebind Transcript…", action: showRebind)
                .accessibilityIdentifier("transcript.rebind")
        }
        if query.isEmpty && space != .source {
            Button("Show Source Dialogue") { space = .source }
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                if !query.isEmpty {
                    iconButton("Previous match", symbol: "chevron.left") { move(-1) }
                        .accessibilityIdentifier("transcript.previousMatch")
                        .disabled(searchTask != nil || total == 0)
                }
                Text(resultsLabel)
                    .foregroundStyle(.secondary)
                    .font(.caption.monospacedDigit())
                    .accessibilityIdentifier("transcript.results")
                if !query.isEmpty {
                    iconButton("Next match", symbol: "chevron.right") { move(1) }
                        .accessibilityIdentifier("transcript.nextMatch")
                        .disabled(searchTask != nil || total == 0)
                }
                Spacer(minLength: 0)
                if let index, !buildingClocks {
                    let count = laneID.map { selected in index.gaps.lazy.filter { $0.laneID == selected }.count } ?? index.gaps.count
                    if space != .currentCut || count > 0 {
                        let title = space == .currentCut ? "Coverage gaps (\(count))" : "Transcript coverage"
                        iconButton(title, symbol: "waveform.badge.exclamationmark", action: showGaps)
                            .accessibilityIdentifier("transcript.gaps")
                    }
                }
                PaneIconButton(title: "Follow Playback", symbol: followPlayback ? "scope" : "location.slash",
                               active: followPlayback, help: "Follow the active word as the playhead moves") {
                    readerPresentation.followsPlayback.toggle()
                }
                .accessibilityValue(followPlayback ? "On" : "Off")
            }
            actionsBar
            if let status = importTask == nil ? status : "Reading transcript…" {
                Text(status)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(status)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, EditorMetrics.paneInset - 6).padding(.vertical, 8)
        .background(.bar)
    }

    private var resultsLabel: String {
        if !query.isEmpty {
            if let matchNumber { return "Match \(matchNumber + 1) of \(total)" }
            return total == 1 ? "1 match" : "\(total) matches"
        }
        return words.count == 1 ? "1 word" : "\(words.count) words"
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        PaneIconButton(title: title, symbol: symbol, action: action)
    }

    private func reload() {
        let previous = restoring ?? place()
        loadTask?.cancel()
        clockTask?.cancel()
        clockTask = nil
        buildingClocks = false
        searchTask?.cancel()
        searchTask = nil
        preparedSearch = nil
        loadingIndex = false
        if let attachmentID, !controller.state.attachments.contains(where: { $0.id == attachmentID }) {
            self.attachmentID = nil
        }
        if index?.attachment?.id != selectedAttachment?.id || controller.state.attachments.isEmpty {
            activePositions = []
            detail = nil
            needsReconciliation = false
        }
        if index?.attachment?.id != selectedAttachment?.id {
            loadedRevision = nil
            index = nil
            document = nil
            refresh()
        }
        guard !controller.state.attachments.isEmpty else {
            restoring = nil
            loadedRevision = nil
            index = nil
            document = nil
            refresh()
            return
        }
        let requested = revision
        let attachmentID = attachmentID
        if let built = controller.cachedIndex(attachmentID: attachmentID, clocks: readerClocks(space)) {
            show(built, for: requested, returningTo: previous)
            return
        }
        loadingIndex = true
        loadTask = Task { @MainActor in
            do {
                let result = try await controller.indexedTranscript(attachmentID: attachmentID, clocks: readerClocks(space))
                // The reader can move to another clock while the index is built.
                try await controller.extend(result, with: readerClocks(space))
                guard !Task.isCancelled, requested == revision else { return }
                show(result, for: requested, returningTo: previous)
            } catch {
                guard !Task.isCancelled, requested == revision else { return }
                index = nil
                document = nil
                loadedRevision = nil
                queuedChoice = nil
                needsReconciliation = false
                buildingClocks = false
                refresh()
                loadingIndex = false
                detail = error.localizedDescription
            }
        }
    }

    /// Shows the scope the reader has moved to. A clock its index has not built is built away
    /// from the main thread first, and until then the reader has no words of it to show.
    private func showScope(_ next: BrowseScope) {
        clockTask?.cancel()
        clockTask = nil
        buildingClocks = false
        func present() {
            refresh()
            followPlayhead(scrolling: false)
            if let pending = pendingSelection, pending.0 == next.space, pending.1.first.attachmentID == index?.attachment?.id, !hasFilter {
                pendingSelection = nil
                reveal(pending.1, in: next.space)
            }
        }
        let clocks = readerClocks(next.space)
        guard let held = index, !held.holds(clocks) else { return present() }
        clearReader()
        buildingClocks = true
        // An index that is being replaced is not added to. The one replacing it is built
        // with these clocks, and showing it ends the wait.
        guard !loadingIndex else { return }
        clockTask = Task { @MainActor in
            do {
                try await controller.extend(held, with: clocks)
            } catch {
                guard !Task.isCancelled, browseScope == next else { return }
                buildingClocks = false
                detail = error.localizedDescription
                return
            }
            guard !Task.isCancelled, browseScope == next, index?.cacheIdentity === held.cacheIdentity else { return }
            buildingClocks = false
            present()
        }
    }

    /// Empties the reader of the words, matches and selection it shows.
    private func clearReader() {
        searchTask?.cancel()
        searchTask = nil
        preparedSearch = nil
        offset = 0
        matchNumber = nil
        matches = []
        total = 0
        selectionStart = nil
        selectionEnd = nil
        activePositions = []
        flowSource = nil
        filteredWords = nil
    }

    private func show(_ result: TranscriptIndex, for requested: Revision, returningTo previous: TranscriptReaderPlace) {
        restoring = nil
        buildingClocks = false
        let earlier = index
        document = result.document
        index = result
        indexGeneration &+= 1
        loadedRevision = requested
        needsReconciliation = false
        if result.attachment?.fingerprint != nil, isMulticam {
            needsReconciliation = result.staleMatches
        }
        if needsReconciliation {
            detail = "Cross-track alignment is out of date."
        } else if result.document.approximateClock, result.attachment?.importOrigin == nil {
            detail = "Approximate clock. Review binding before editing."
        } else {
            detail = nil
        }
        loadingIndex = false
        if previous.owner == requested.owner, previous.attachmentID == requested.attachment,
           previous.resultID == requested.resultID, previous.scope == browseScope {
            restore(previous, in: result, after: earlier)
        } else {
            refresh()
        }
        followPlayhead(scrolling: false)
        if let pending = pendingSelection, pending.1.first.attachmentID == result.attachment?.id {
            pendingSelection = nil
            reveal(pending.1, in: pending.0)
        }
        if let queued = queuedChoice {
            queuedChoice = nil
            if let word = result.revalidatedPaneWord(queued.word, in: space, after: earlier) {
                choose(word, extending: queued.extending, seek: queued.seek)
            }
        }
    }

    /// What the reader shows now, described by words that a later index can find again.
    private func place() -> TranscriptReaderPlace {
        let top = viewport.view?.topWord ?? viewport.lastTopWord ?? 0
        return TranscriptReaderPlace(owner: loadedRevision?.owner ?? session.mcpHandle, attachmentID: loadedRevision?.attachment,
                              resultID: loadedRevision?.resultID, selectedAttachmentID: attachmentID, scope: browseScope,
                              searchText: searchText, query: query,
                              anchor: words.indices.contains(top) ? words[top] : nil, anchorIndex: top, selectionStart: selectionStart,
                              selectionEnd: selectionEnd, matchNumber: matchNumber,
                              matchWord: matchNumber.flatMap { number in
                                  matches.indices.contains(number - offset) ? matches[number - offset].words.first : nil
                              })
    }

    /// Restores the scroll position, selection and match the reader showed before its index was replaced.
    private func restore(_ place: TranscriptReaderPlace, in result: TranscriptIndex, after earlier: TranscriptIndex?) {
        searchTask?.cancel()
        searchTask = nil
        loadWords(from: result)
        guard place.query == query else { return refresh() }
        guard query.isEmpty else {
            let number = place.matchNumber ?? 0
            searchPage(in: result, pageOffset: number / transcriptMatchBatchSize * transcriptMatchBatchSize,
                       revealMatch: number, seek: false, returningTo: place.matchWord, after: earlier)
            return
        }
        // A word names one occurrence. It is followed into a renamed clip only when the cut
        // held it once before the edit, so neither the selection nor the reader moves to a replay.
        func found(_ word: TranscriptOccurrence?) -> TranscriptOccurrence? {
            word.flatMap { word in
                result.revalidatedPaneWord(word, in: space, after: earlier)
            }
        }
        let start = found(place.selectionStart)
        let end = found(place.selectionEnd)
        func position(of word: TranscriptOccurrence) -> Int? {
            filteredWords.map { $0.position(of: word.id) } ?? result.position(of: word.id, space: space)
        }
        // A word the edit removed has no successor. The word nearest its time takes its place.
        let kept = found(place.anchor).flatMap(position)
        let position = kept ?? place.anchor.flatMap { anchor in
            filteredWords.map { $0.nearestPosition(to: anchor.range.from) }
                ?? result.nearestPanePosition(to: anchor.range.from, in: space)
        }
        matchNumber = nil
        selectionStart = end == nil ? nil : start
        selectionEnd = start == nil ? nil : end
        let anchor = position ?? place.anchorIndex
        scrollRequest = .init(word: max(0, min(words.count - 1, anchor)), atTop: true)
    }

    private func loadWords(from index: TranscriptIndex) {
        let items = index.readAll(space: space, filter: filter)
        filteredWords = hasFilter ? TranscriptPaneWordList(items) : nil
        let lane = laneID.flatMap { id in multicam.project?.mixLanes.first { $0.id == id } }
        flowSource = TranscriptFlowSource(words: items, speakers: index.speakers, tracks: index.document.tracks,
                                          lane: lane.map { ($0.id, $0.label) }, showsTakes: hasMultipleOccurrences)
    }

    private func refresh() {
        searchTask?.cancel()
        searchTask = nil
        preparedSearch = nil
        offset = 0
        matchNumber = nil
        matches = []
        total = 0
        selectionStart = nil
        selectionEnd = nil
        activePositions = []
        scrollRequest = .init(word: 0, atTop: true)
        guard let index else { flowSource = nil; filteredWords = nil; return }
        loadWords(from: index)
        if !query.isEmpty { searchPage(in: index, pageOffset: 0, revealMatch: 0, seek: false) }
    }

    private func searchPage(in index: TranscriptIndex, pageOffset: Int, revealMatch: Int?, seek: Bool,
                            returningTo previous: TranscriptOccurrence? = nil, after earlier: TranscriptIndex? = nil) {
        guard readerReady else { return }
        searchTask?.cancel()
        let query = query
        let clock = space
        let filter = filter
        let scope = browseScope
        let expected = revision
        let generation = indexGeneration
        let cachedSearch = preparedSearch.flatMap { cached in
            cached.query == query && cached.scope == scope && cached.indexGeneration == generation ? cached.result : nil
        }
        searchTask = Task { @MainActor in
            let worker = Task.detached(priority: .userInitiated) { () -> (TranscriptIndex.PreparedSearch, TranscriptPage<TranscriptMatch>)? in
                guard let search = cachedSearch ?? (try? index.prepareSearch(query, space: clock, filter: filter)),
                      !Task.isCancelled else { return nil }
                return (search, search.page(offset: pageOffset, limit: transcriptMatchBatchSize))
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            searchTask = nil
            guard let (search, page) = result, readerReady, expected == revision,
                  query == self.query, scope == browseScope, generation == indexGeneration else { return }
            if cachedSearch == nil {
                preparedSearch = PreparedSearch(query: query, scope: scope, indexGeneration: generation, result: search)
            }
            if page.total > 0, pageOffset >= page.total {
                let last = page.total - 1
                searchPage(in: index, pageOffset: last / transcriptMatchBatchSize * transcriptMatchBatchSize,
                           revealMatch: last, seek: seek, returningTo: previous, after: earlier)
                return
            }
            offset = pageOffset
            total = page.total
            matches = page.items
            if total == 0 {
                matchNumber = nil
                selectionStart = nil
                selectionEnd = nil
            } else if let previous, !matches.isEmpty {
                // The match the reader was on, found again by its word or else by its time.
                let same = index.revalidatedPaneWord(previous, in: clock, after: earlier)
                let starts = page.items.map { $0.words.first }
                let distances = starts.map { abs(($0?.range.from.seconds ?? .infinity) - previous.range.from.seconds) }
                let nearest = same.flatMap { word in starts.firstIndex { $0?.id == word.id } }
                    ?? distances.indices.min { distances[$0] < distances[$1] }
                showMatch(pageOffset + (nearest ?? 0), seek: false)
            } else if let revealMatch, total > 0 {
                showMatch(min(revealMatch, total - 1), seek: seek)
            }
        }
    }

    private func runSearch() {
        query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        searchTask = nil
        preparedSearch = nil
        matchNumber = nil
        matches = []
        total = 0
        selectionStart = nil
        selectionEnd = nil
        if query.isEmpty {
            followPlayhead(scrolling: false)
        } else if let index {
            searchPage(in: index, pageOffset: 0, revealMatch: 0, seek: false)
        }
    }

    private func move(_ direction: Int) {
        guard total > 0 else { return }
        showMatch(((matchNumber ?? (direction < 0 ? 0 : -1)) + direction + total) % total)
    }

    private func showMatch(_ number: Int, seek: Bool = true) {
        if !(offset..<offset + matches.count).contains(number) {
            guard let index else { return }
            searchPage(in: index, pageOffset: number / transcriptMatchBatchSize * transcriptMatchBatchSize, revealMatch: number, seek: seek)
            return
        }
        guard matches.indices.contains(number - offset),
              let first = matches[number - offset].words.first,
              let last = matches[number - offset].words.last else { return }
        matchNumber = number
        choose(first, extending: false, seek: seek)
        selectionEnd = last
        if let pos = readerPosition(first) { scrollRequest = .init(word: pos) }
    }

    private func choose(_ word: TranscriptOccurrence, extending: Bool, seek: Bool = true) {
        guard readerReady, word.timelineRevision == controller.timelineRevision else {
            // A click that lands while an edit is indexed chooses the same word once it is.
            if loadingIndex, index != nil { queuedChoice = (word, extending, seek) }
            return
        }
        if extending, let start = selectionStart {
            guard space != .source || start.trackID == word.trackID else { return }
        } else {
            selectionStart = word
        }
        selectionEnd = word
        if seek {
            stopContextPlayback()
            perform {
                try controller.seek(word, space: space, attachmentID: word.attachmentID)
                if let attachment = word.attachmentID ?? selectedAttachment?.id,
                   let speaker = word.speakerID ?? word.originalSpeakerID {
                    session.presentation.selectedTranscriptSpeaker = .init(
                        binding: .init(attachmentID: attachment, speakerID: speaker), time: session.participantTimelineTime)
                } else {
                    session.presentation.selectedTranscriptSpeaker = nil
                }
            }
        }
    }

    private func selectSentence(_ word: TranscriptOccurrence) {
        guard readerReady, let index,
              let endpoints = TranscriptSelectionExpansion.sentence.endpoints(from: word, to: word,
                                                                                in: index, space: space) else { return }
        selectionStart = endpoints.first
        selectionEnd = endpoints.last
        if let position = readerPosition(endpoints.first) { scrollRequest = .init(word: position) }
        dialogueFocused = true
    }

    private func splitSentence(_ word: TranscriptOccurrence) {
        selectSentence(word)
        Task { @MainActor in showEdit(.split) }
    }

    private func markTimelineBoundary(at word: TranscriptOccurrence, isIn: Bool) {
        guard readerReady, let index else { return }
        selectSentence(word)
        let pair = TranscriptSelectionExpansion.sentence.endpoints(from: word, to: word, in: index, space: space)
        let endpoint = isIn ? pair?.first.range.from : pair?.last.range.to
        guard let endpoint else { return }
        if isMulticam {
            guard space == .currentCut, multicam.assemblyPreview else {
                status = "Timeline marks from the transcript require Current Cut assembly view."
                return
            }
            multicam.seekAssembly(at: endpoint, scrubbing: false)
            if isIn { multicam.markIn = multicam.markAnalysisTime() }
            else { multicam.markOut = multicam.markAnalysisTime() }
        } else {
            guard space == .currentCut else {
                status = "Timeline marks from the transcript require Current Cut view."
                return
            }
            editor.seek(endpoint.seconds)
            if isIn { editor.setIn() } else { editor.setOut() }
        }
        let timestamp = timelineTime(endpoint.seconds, milliseconds: true)
        status = isIn ? "Marked In at \(timestamp)." : "Marked Out at \(timestamp)."
    }

    private func followMulticam(_ output: RationalTime, scrolling: Bool = true) {
        guard readerReady, followPlayback else { return }
        guard let position = MulticamTranscriptPlaybackPosition.resolve(
            output: output, readerSpace: space, assemblyPreview: multicam.assemblyPreview,
            interval: multicam.interval(at: output), assemblyItems: multicam.assemblyItems,
            assemblyStart: multicam.assemblyStart(at:)
        ) else {
            if !activePositions.isEmpty { activePositions = [] }
            return
        }
        follow(position.time, playbackSpace: position.space, scrolling: scrolling)
    }

    private func followPlayhead(scrolling: Bool) {
        if isMulticam {
            followMulticam(multicam.preview.time, scrolling: scrolling)
        } else if let time = timelineRationalTime(editor.playhead) {
            follow(time, scrolling: scrolling)
        }
    }

    private func follow(_ time: RationalTime, playbackSpace: TranscriptSpace = .currentCut, scrolling: Bool = true) {
        guard readerReady, followPlayback, let index else { return }
        let positions = index.activePanePositions(at: time, playbackSpace: playbackSpace,
                                                  readerSpace: space, scoped: filteredWords)
        if activePositions != positions {
            activePositions = positions
            if scrolling, query.isEmpty, let position = positions.first { scrollRequest = .init(word: position) }
        }
    }

    private func handleKey(_ event: NSEvent, _ modifiers: NSEvent.ModifierFlags) -> Bool {
        if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
            searchFocused = true
            return true
        }
        guard readerReady, dialogueFocused, modifiers.isEmpty || modifiers == .shift else { return false }
        if event.keyCode == 53 {
            dialogueFocused = false
            selectionStart = nil
            selectionEnd = nil
            return true
        }
        guard event.keyCode == 123 || event.keyCode == 124 else { return false }
        guard !words.isEmpty else { return true }
        let direction = event.keyCode == 123 ? -1 : 1
        if modifiers == .shift, !query.isEmpty, let index, let end = selectionEnd, let start = selectionStart,
           let position = index.position(of: end.id, space: space), position + direction >= 0,
           let adjacent = index.read(space: space, offset: position + direction, limit: 1).items.first,
           space != .source || adjacent.trackID == start.trackID {
            reveal(.init(first: start, last: adjacent), in: space)
            perform { try controller.seek(adjacent, space: space, attachmentID: adjacent.attachmentID ?? attachmentID) }
            return true
        }
        let current = selectionEnd.flatMap(readerPosition) ?? (direction == 1 ? -1 : words.count)
        let destination = current + direction
        if words.indices.contains(destination) {
            if space == .source, modifiers == .shift, let start = selectionStart,
               words[destination].trackID != start.trackID { return true }
            choose(words[destination], extending: modifiers == .shift)
            scrollRequest = .init(word: destination)
            return true
        }
        return true
    }

    private func reveal(_ selection: TranscriptTimeSelection, in clock: TranscriptSpace) {
        let newAttachment = selection.first.attachmentID
        if !readerReady || newAttachment != index?.attachment?.id || space != clock || hasFilter {
            pendingSelection = (clock, selection)
            attachmentID = newAttachment
            space = clock
            speakerID = nil
            laneID = nil
            trackID = nil
            sourceID = nil
            file = nil
            clipID = nil
            assemblyIndex = nil
            return
        }
        guard let index,
              let first = index.occurrence(id: selection.first.id, space: clock),
              let last = index.occurrence(id: selection.last.id, space: clock),
              let position = index.position(of: first.id, space: clock) else {
            alert = "The chosen passage changed. Search the project transcripts again."
            return
        }
        searchText = ""
        query = ""
        searchTask?.cancel()
        searchTask = nil
        matchNumber = nil
        selectionStart = first
        selectionEnd = last
        scrollRequest = .init(word: position)
        dialogueFocused = true
    }

    private func readerPosition(_ word: TranscriptOccurrence) -> Int? {
        if let filteredWords { return filteredWords.position(of: word.id) }
        return index?.position(of: word.id, space: space)
    }

    private var flowSelection: TranscriptFlowSelection? {
        guard let start = selectionStart, let end = selectionEnd,
              let first = readerPosition(start), let last = readerPosition(end) else { return nil }
        return .init(positions: min(first, last)...max(first, last), track: space == .source ? start.trackID : nil)
    }

    private func speakerName(_ id: String?) -> String {
        guard let id else { return "Unknown speaker" }
        return (index?.speakers ?? document?.speakers ?? []).first(where: { $0.id == id })?.name ?? id
    }

    private func displaySource(_ id: String) -> String {
        if let sources = multicam.project?.sources, let source = sources.first(where: { $0.id == id }) {
            let name = source.name ?? URL(fileURLWithPath: source.file).lastPathComponent
            let duplicates = sources.filter { ($0.name ?? URL(fileURLWithPath: $0.file).lastPathComponent) == name }
            return duplicates.count > 1 ? name + " · " + source.id : name
        }
        let url = URL(fileURLWithPath: id)
        let name = url.lastPathComponent
        let files = Set(controller.state.attachments.flatMap(\.bindings).compactMap(\.file)
                        + editor.sequenceClips.flatMap { [$0.file, $0.originalFile].compactMap { $0 } })
        let duplicates = files.filter { URL(fileURLWithPath: $0).lastPathComponent == name }
        return duplicates.count > 1 ? name + " · " + url.deletingLastPathComponent().path : name
    }

    private var hasMultipleOccurrences: Bool {
        isMulticam ? multicam.assemblyItems.count > 1 : editor.timelineClips.count > 1
    }

    private func trackLabel(_ track: TranscriptTrack) -> String {
        if let stream = track.streamIndex { return "\(track.name) · Stream \(stream)" }
        return track.name
    }

    private func wordDescription(_ word: TranscriptOccurrence) -> String {
        var parts = [timelineTime(word.range.from.seconds, milliseconds: true), speakerName(word.speakerID)]
        if word.partial { parts.append("Partial word") }
        if word.approximate { parts.append("Approximate clock") }
        if word.audibility == .inferred { parts.append("Inferred on the routed track") }
        if word.staleMatches { parts.append("Stale cross-track matches") }
        return parts.joined(separator: ", ")
    }

    private func perform<T>(_ action: () throws -> T) {
        do { _ = try action() } catch { alert = error.localizedDescription }
    }
}

extension TranscriptPane: Equatable {
    /// The pane reads its session through its own observers. An editor that redraws for
    /// every preview frame hands it the same session each time.
    nonisolated static func == (first: TranscriptPane, second: TranscriptPane) -> Bool {
        first.session === second.session
    }
}

extension TranscriptPane {
    private var selectedAttachment: TranscriptAttachment? {
        try? controller.attachment(id: attachmentID)
    }

    private var selection: TranscriptTimeSelection? {
        guard readerReady, let start = selectionStart, let end = selectionEnd else { return nil }
        if start.range.from == end.range.from, let index,
           let a = index.position(of: start.id, space: space), let b = index.position(of: end.id, space: space) {
            return a <= b ? .init(first: start, last: end) : .init(first: end, last: start)
        }
        return start.range.from <= end.range.from ? .init(first: start, last: end) : .init(first: end, last: start)
    }

    private func address(_ pair: TranscriptTimeSelection, in space: TranscriptSpace,
                         kind: TranscriptWordSelection.Kind = .phrase, leading: RationalTime? = nil,
                         trailing: RationalTime? = nil) -> TranscriptWordSelection {
        transcriptAddress(from: pair.first, through: pair.last, space: space,
                          attachment: pair.first.attachmentID ?? selectedAttachment?.id, kind: kind,
                          leading: leading, trailing: trailing)
    }

    private func attachmentLabel(_ attachment: TranscriptAttachment) -> String {
        func base(_ attachment: TranscriptAttachment) -> String {
            let sources = Set(attachment.bindings.compactMap { $0.sourceID ?? $0.file })
            guard let source = sources.sorted().first else { return "Unbound Transcript" }
            return displaySource(source) + (sources.count > 1 ? " + \(sources.count - 1)" : "")
        }
        let label = base(attachment)
        let siblings = controller.state.attachments.filter { base($0) == label }
        if siblings.count <= 1 { return label }
        let position = (siblings.firstIndex(where: { $0.id == attachment.id }) ?? 0) + 1
        return "\(label) · Transcript \(position)"
    }

    private var actionsBar: some View {
        HStack(spacing: 4) {
            Menu("Selection", systemImage: "text.cursor") {
                Button("Play Context", systemImage: "play.fill", action: playContext)
                Button("Inspect Word Evidence", action: showEvidence)
                Divider()
                Button("Mark Selection") { mark(.phrase) }
                Button("Mark Gap") { mark(.gap) }
                Menu("Expand Selection") {
                    Button("One Word Earlier") { expand(.earlier) }
                    Button("One Word Later") { expand(.later) }
                    Button("Sentence") { expand(.sentence) }
                    Button("Speaker Turn") { expand(.speakerTurn) }
                    Button("Include Preceding Question") { expand(.precedingQuestion) }
                }
                Divider()
                Button("Split at Word Edge…") { showEdit(.split) }
                Button("Trim Start to Selection…") { showEdit(.trimStart) }
                Button("Trim End to Selection…") { showEdit(.trimEnd) }
                Button("Delete Selected Time…", role: .destructive) { showEdit(.delete) }
                Button("Tighten Pause…") { showEdit(.tighten) }
                Button("Protect Pause…") { showNamedChange("Protect Pause", gap: true) { .pauseProtection(name: $0) } }
                if isMulticam, let word = selection?.first,
                   word.groupRange != nil || selection?.last.groupRange != nil {
                    let preferred = suggestedAngle(for: word.speakerID)
                    Button("Switch Angle at Dialogue…") { showEdit(.switchAngle) }
                    if let speaker = word.speakerID, let project = multicam.project {
                        Menu("Suggested Angle for " + speakerName(speaker)) {
                            Button("No Preference") { rememberAngle(nil, for: speaker) }
                            ForEach(project.angles, id: \.id) { angle in
                                Button {
                                    rememberAngle(angle.id, for: speaker)
                                } label: {
                                    if angle.id == preferred {
                                        Label(angle.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(angle.displayName)
                                    }
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("Correct Text…", action: showTextCorrection)
                Button("Rename Speaker…", action: showRenameSpeaker)
                    .disabled(selection?.first.speakerID == nil)
                Menu("Assign or Split Speaker") {
                    ForEach(index?.speakers ?? document?.speakers ?? [], id: \.id) { speaker in
                        Button(speaker.name) { correct(.assignSpeaker(speakerID: speaker.id)) }
                    }
                    Button("New Speaker…") { showNamedChange("New Speaker") { .splitSpeaker(speakerID: ProjectIdentifier.make(), name: $0) } }
                }
                if let speaker = selection?.first.speakerID {
                    Menu("Merge Speaker Into") {
                        ForEach((index?.speakers ?? document?.speakers ?? []).filter { $0.id != speaker }, id: \.id) { target in
                            Button(target.name) { correct(.mergeSpeakers(sourceID: speaker, targetID: target.id), anchored: false) }
                        }
                    }
                }
                Divider()
                Button("Save Named Select…") { showNamedChange("Save Named Select") { .namedSelect(name: $0) } }
                Button("Add to Ordered Selects") { addToOrderedSelects() }
                Button("Queue Excerpt…") { showEdit(.queue, defaultName: selectedText()) }
                Button("Copy Quote with References", action: copyQuote)
            }
            .barMenu()
            .accessibilityIdentifier("transcript.actions")
            .disabled(selection == nil || loadingIndex)

            Menu("Review", systemImage: "list.bullet.rectangle") {
                Button("Coverage Gaps…", action: showGaps)
                Button("Compare Takes…") { showEditorial(.takes) }
                Button("Align Script…") { showEditorial(.script) }
                Button("Review Restarts and Fillers…") { showEditorial(.suggestions) }
                Button("Named Selects and Corrections…", action: showAuthored)
            }
            .barMenu()
            .accessibilityIdentifier("transcript.reviewMenu")
            Spacer(minLength: 0)
            if !basket.items.isEmpty {
                BarButton("Selects \(basket.items.count)", symbol: "list.number", action: showOrderedSelects)
                    .accessibilityIdentifier("transcript.orderedSelects")
            }
        }
    }

    /// A bounded recognition job is meaningful for sequence clips only. Multicam marks
    /// are in group or assembly coordinates and need a group-aware source resolver.
    private var markedRange: MulticamRange? {
        guard !isMulticam, let markIn = editor.markIn, let markOut = editor.markOut,
              let from = timelineRationalTime(markIn), let to = timelineRationalTime(markOut),
              from < to else { return nil }
        return .init(from: from, to: to)
    }

    private func showMarkedRangeSetup() {
        guard let range = markedRange else { return }
        do {
            let segments = try controller.sourceSegments(for: range)
            guard !segments.isEmpty else {
                throw CutError(code: "transcript_range_unavailable",
                               message: "The marked range contains no audio clips.")
            }
            let context = try controller.assetContext()
            func resolvedPath(_ file: String) -> String {
                CutProject.mediaURL(file, relativeTo: context).standardizedFileURL.resolvingSymlinksInPath().path
            }
            let grouped = Dictionary(grouping: segments, by: { resolvedPath($0.file) })
            guard grouped.count == segments.count || grouped.values.allSatisfy({ $0.count == 1 }) else {
                throw CutError(code: "transcript_range_ambiguous",
                               message: "The marked range includes repeated portions of one source. Mark one clip at a time.")
            }
            showSetup(sourceRanges: Dictionary(uniqueKeysWithValues: segments.map { (resolvedPath($0.file), $0.sourceRange) }),
                      status: "Preparing transcription for the marked range…")
        } catch {
            alert = error.localizedDescription
        }
    }

    private func angleChoices(_ word: TranscriptOccurrence, edge: TranscriptEditRequest.Edge) -> [TranscriptAngleChoice] {
        guard let group = word.groupRange, let project = multicam.project else { return [] }
        let at = edge == .start ? group.from : group.to
        guard project.range.contains(at) else { return [] }
        let preferred = suggestedAngle(for: word.speakerID)
        return project.angles.compactMap { angle in
            guard let source = project.pictureSource(for: angle.id, at: at),
                  let media = multicam.media[source.id], let video = media.videoStream,
                  let local = try? at.subtracting(source.offset) else { return nil }
            let end = video.duration > .zero ? (try? video.start.adding(video.duration)) ?? media.duration : media.duration
            guard local >= video.start, local < min(end, media.duration) else { return nil }
            guard let picture = MulticamPicturePosition.at(local, source: source.id, media: media, spanIndex: 0) else {
                return nil
            }
            let time = timelineTime(picture.frameTime.seconds, milliseconds: true)
            let suffix = angle.id == preferred ? " · Suggested" : ""
            return TranscriptAngleChoice(id: angle.id, label: "\(displaySource(angle.id)) · \(time)\(suffix)")
        }
    }

    private func suggestedAngle(for speaker: String?) -> String? {
        guard let speaker, let attachment = selectedAttachment else { return nil }
        return TranscriptSuggestedCameras.forAttachments(controller.state.attachments.map(\.id),
                                                         data: suggestedAnglesData)[attachment.id]?[speaker]
    }

    private func rememberAngle(_ angle: String?, for speaker: String) {
        guard let attachment = selectedAttachment else { return }
        TranscriptSuggestedCameras.set(angle, attachment: attachment.id, speaker: speaker, in: session.editor.preferences)
    }

    /// Read from Settings when a sheet is made. Nothing a sheet changes is written back.
    private var sheetDefaults: TranscriptSheetDefaults { TranscriptSheetDefaults(preferences: session.editor.preferences) }

    /// Where the transcript and caption save panels start. Automatic keeps the rule they always had;
    /// another Settings choice starts this window's session, and a folder chosen in a panel wins after that.
    private var transcriptExportDirectory: URL? {
        let preferences = session.editor.preferences
        let mode = preferences.exportStartFolder
        guard mode != .automatic else { return transcriptPanelDirectory }
        let projectURL = isMulticam ? multicam.projectURL : editor.projectURL
        return ExportStartFolder.resolve(
            mode: mode, chosenFolder: preferences.exportStartFolderPath.isEmpty ? nil : URL(fileURLWithPath: preferences.exportStartFolderPath),
            projectFile: projectURL.flatMap { ProjectDraft.isManaged($0) ? nil : $0.resolvingSymlinksInPath() },
            sourceRecording: transcriptSourceRecording, sessionFolder: session.transcriptPaneMemory.exportFolder,
            automatic: transcriptPanelDirectory
        ).directory
    }

    private var transcriptSourceRecording: URL? {
        if isMulticam, multicam.project != nil { return multicam.transcriptSourceRecording }
        return editor.transcriptSourceRecording
    }

    private var transcriptPanelDirectory: URL? {
        if let projectURL = isMulticam ? multicam.projectURL : editor.projectURL {
            return projectURL.resolvingSymlinksInPath().deletingLastPathComponent()
        }
        if isMulticam, let project = multicam.project {
            let groupTime = multicam.groupTime(at: multicam.preview.currentTime())
            let source = project.selection(at: groupTime).flatMap { project.pictureSource(for: $0.angle, at: groupTime) }
                ?? project.sources.first
            return source.map { URL(fileURLWithPath: $0.file).deletingLastPathComponent() }
        }
        if let sourceID = editor.analysisPlayheadSourceID, let media = editor.analysisSourceMedia[sourceID] {
            return media.url.deletingLastPathComponent()
        }
        return editor.sequenceClips.first.map { URL(fileURLWithPath: $0.file).deletingLastPathComponent() }
    }

    private func chooseImport() {
        guard importTask == nil else { return }
        let owner = session.mcpHandle
        let panel = NSOpenPanel()
        panel.directoryURL = transcriptPanelDirectory
        panel.prompt = "Choose"
        panel.message = "Choose a Transcriberrr JSON, SubRip, or WebVTT file."
        panel.allowedContentTypes = [.json] + ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        let receive: (NSApplication.ModalResponse) -> Void = { result in
            guard result == .OK, let url = panel.url else { return }
            guard let format = TranscriptFormat(rawValue: url.pathExtension.lowercased()), format != .text else {
                alert = "Choose a JSON, SRT, or VTT transcript."
                return
            }
            guard owner == session.mcpHandle else { return }
            status = nil
            importTask = Task { @MainActor in
                defer { if !Task.isCancelled { importTask = nil } }
                let worker = Task.detached(priority: .userInitiated) {
                    try LiveTranscriptController.readImport(url, format: format)
                }
                do {
                    let transcript = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                    guard !Task.isCancelled, owner == session.mcpHandle else { return }
                    status = nil
                    sheet = TranscriptPaneSheet("Import Transcript") {
                        TranscriptBindingsForm(tracks: transcript.tracks, choices: bindingChoices, bindings: [], origin: nil,
                                               applyTitle: "Import Transcript") { bindings, origin in
                            guard owner == session.mcpHandle else {
                                throw CutError(code: "stale_transcript", message: "The project changed. Choose the transcript again.")
                            }
                            let attached = try await controller.attachImportedTranscript(transcript, bindings: bindings, origin: origin)
                            attachmentID = attached.id
                            sheet = nil
                            status = nil
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    status = nil
                    alert = error.localizedDescription
                }
            }
        }
        if let window = session.window { panel.beginSheetModal(for: window, completionHandler: receive) }
        else { panel.begin(completionHandler: receive) }
    }

    private var bindingChoices: [TranscriptBindingChoice] {
        if isMulticam, let project = multicam.project {
            return project.sources.flatMap { source in
                let name = "\(source.displayName) [\(source.id)]"
                return (multicam.media[source.id]?.streams ?? []).filter { $0.kind == "audio" }.map {
                    TranscriptBindingChoice(sourceID: source.id, file: nil, streamIndex: $0.index,
                                            label: "\(name) · Stream \($0.index)")
                }
            }
        }
        let clips = editor.sequenceClips
        let originals = Set(clips.compactMap(\.originalFile))
        let replacements = Set(clips.filter { $0.originalFile != nil }.map(\.file))
        let files = Set(clips.map(\.file)).union(originals)
        return files.sorted().flatMap { file in
            let url = URL(fileURLWithPath: file)
            let label = originals.contains(file) ? "Original recording" : replacements.contains(file) ? "Replacement audio" : "Recording"
            let streams = (try? editor.transcriptMediaInfo(for: file))?.streams ?? []
            return streams.filter { $0.kind == "audio" }.map {
                TranscriptBindingChoice(sourceID: nil, file: file, streamIndex: $0.index,
                                        label: "\(url.lastPathComponent) · \(label) · Stream \($0.index) · \(url.deletingLastPathComponent().path)")
            }
        }
    }

    private func showRebind() {
        guard let attachment = selectedAttachment, let transcript = document else { return }
        sheet = TranscriptPaneSheet("Rebind Transcript") {
            TranscriptBindingsForm(tracks: transcript.tracks, choices: bindingChoices, bindings: attachment.bindings,
                                   origin: attachment.importOrigin, applyTitle: "Rebind Transcript") { bindings, origin in
                try controller.bind(attachmentID: attachment.id, bindings: bindings, origin: origin)
                sheet = nil
            }
        }
    }

    private func showAttachment() {
        guard let attachment = selectedAttachment, let document else { return }
        let context = try? controller.assetContext()
        let snapshot = controller.project
        let bindings = Dictionary(uniqueKeysWithValues: attachment.bindings.map { binding in
            (binding.trackID, context.map { binding.sourceStatus(in: snapshot, relativeTo: $0) } ?? .unverified)
        })
        sheet = TranscriptPaneSheet("Transcript Attachment") {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("Clock", value: document.clock.rawValue.capitalized)
                    LabeledContent("Timing", value: document.approximateClock && attachment.importOrigin == nil ? "Approximate" : "Declared")
                    if let origin = attachment.importOrigin { LabeledContent("Cue origin", value: origin.description) }
                    LabeledContent("Words and cues", value: String(document.words.count))
                    ForEach(document.tracks, id: \.id) { track in
                        let binding = attachment.bindings.first(where: { $0.trackID == track.id })
                        VStack(alignment: .leading, spacing: 3) {
                            Text(trackLabel(track)).font(.headline)
                            Text(coverageLabel(track.coverage))
                            if let binding {
                                let source = binding.sourceID ?? binding.file ?? "Unbound"
                                Text("\(displaySource(source)) · Stream \(binding.streamIndex) · Offset \(binding.offset.description)")
                                    .foregroundStyle(.secondary)
                                if let status = bindings[track.id], status != .available {
                                    Label(bindingStatus(status), systemImage: "exclamationmark.triangle")
                                        .foregroundStyle(.orange)
                                }
                            } else {
                                Label("Unbound audio stream", systemImage: "link.badge.plus").foregroundStyle(.orange)
                            }
                        }
                    }
                    if bindings.values.contains(where: { $0 != .available }) || attachment.bindings.count < document.tracks.count {
                        Button("Rebind Transcript…", action: showRebind)
                    }
                }
                .padding(2)
            }
            .frame(minHeight: 120, idealHeight: 230, maxHeight: 360)
            .textSelection(.enabled)
        }
    }

    private func bindingStatus(_ status: TranscriptBindingStatus) -> String {
        switch status {
        case .available: "Verified Media"
        case .unverified: "Unverified Media"
        case .offline: "Media Offline"
        case .changed: "Media Changed"
        case .unbound: "Unbound Audio Stream"
        case .bindingMissing: "Source Removed from Project"
        }
    }

    private func coverageLabel(_ coverage: TranscriptCoverage) -> String {
        switch coverage {
        case .recognized: "Recognized"
        case .skipped: "Skipped recognition"
        case .failed: "Recognition failed"
        case .coverageOnly: "Camera coverage only"
        }
    }

    private func confirmDetach() {
        guard let attachment = selectedAttachment else { return }
        sheet = TranscriptPaneSheet("Detach Transcript", actionTitle: "Detach", action: {
            try controller.detach(attachmentID: attachment.id)
            attachmentID = nil
            sheet = nil
        }) {
            Text("Remove this transcript attachment from the project?")
        }
    }

    private func showExport(captions: Bool = false) {
        let requested = revision
        guard let attachmentID = selectedAttachment?.id else { return }
        let defaults = sheetDefaults
        sheet = TranscriptPaneSheet(captions ? "Export Captions" : "Export Transcript") {
            TranscriptExportForm(space: captions ? .currentCut : space, isMulticam: isMulticam,
                                 captions: captions, tracks: document?.tracks ?? [],
                                 privacyWarning: controller.project.participants.transcriptExportWarning,
                                 defaultFormat: defaults.exportFormat) { format, clock, trackID in
                let panel = NSSavePanel()
                panel.directoryURL = transcriptExportDirectory
                let fileExtension = format == .text ? "txt" : format.rawValue
                if let type = UTType(filenameExtension: fileExtension) { panel.allowedContentTypes = [type] }
                let basename = captions ? "Captions" : "Transcript"
                panel.nameFieldStringValue = "\(basename)-\(clock.rawValue).\(fileExtension)"
                let save: (NSApplication.ModalResponse) -> Void = { result in
                    guard result == .OK, let url = panel.url else { return }
                    if session.editor.preferences.exportStartFolder != .automatic {
                        session.transcriptPaneMemory.exportFolder = url.deletingLastPathComponent()
                    }
                    guard requested == revision else {
                        alert = "The transcript changed. Choose the export options again."
                        return
                    }
                    status = "Exporting transcript…"
                    Task { @MainActor in
                        do {
                            let index = try await controller.indexedTranscript(attachmentID: attachmentID, clocks: [clock])
                            try await Task.detached(priority: .userInitiated) {
                                let data = try captions
                                    ? TranscriptCodec.encodeCaptions([index], space: clock, filter: .init(trackID: trackID),
                                                                     limits: defaults.captionLimits)
                                    : TranscriptCodec.encode(index, space: clock, format: format)
                                try data.write(to: url, options: .atomic)
                            }.value
                            status = "Exported \(url.lastPathComponent)."
                        } catch {
                            status = nil
                            alert = error.localizedDescription
                        }
                    }
                }
                if let window = session.window?.attachedSheet { panel.beginSheetModal(for: window, completionHandler: save) }
                else { panel.begin(completionHandler: save) }
            }
        }
    }

    private func mark(_ kind: TranscriptWordSelection.Kind) {
        guard let selection else { return }
        perform {
            let marked = try controller.mark(address(selection, in: space, kind: kind), attachmentID: attachmentID)
            let length = try marked.range.to.subtracting(marked.range.from)
            status = "Marked \(timelineTime(length.seconds, milliseconds: true))."
        }
    }

    private func showEvidence() {
        guard let word = selection?.first else { return }
        var evidenceRows = word.observations
        if let primary = word.observation, !evidenceRows.contains(primary) { evidenceRows.append(primary) }
        let rejected = (word.matchReviews ?? []).filter { $0.disposition == .rejected }.map(\.observation)
        evidenceRows.append(contentsOf: rejected)
        let read = try? controller.editRevision(attachmentID: word.attachmentID ?? attachmentID)
        sheet = TranscriptPaneSheet("Word Evidence") {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(word.text).font(.title3)
                    if word.text != word.originalText { LabeledContent("Original wording", value: word.originalText) }
                    LabeledContent("Speaker", value: speakerName(word.speakerID))
                    if let label = word.laneLabel, let slot = word.laneColorSlot {
                        LabeledContent("Lane") { TranscriptLaneChip(label: label, colorSlot: slot) }
                    }
                    if let laneIDs = word.heardOnLaneIDs, !laneIDs.isEmpty, let project = multicam.project {
                        LabeledContent("Also heard on") {
                            VStack(alignment: .trailing) {
                                ForEach(project.mixLanes.filter { laneIDs.contains($0.id) }) { lane in
                                    TranscriptLaneChip(label: lane.label, colorSlot: lane.colorSlot)
                                }
                            }
                        }
                    }
                    LabeledContent("Timing", value: wordDescription(word))
                    if let routed = word.routedStreamIndex {
                        LabeledContent("Routed stream", value: "\(word.routedSourceID.map(displaySource) ?? "Program") · \(routed)")
                    }
                    ForEach(Array(evidenceRows.enumerated()), id: \.offset) { row in
                        let evidence = row.element
                        VStack(alignment: .leading, spacing: 4) {
                            Text(document?.tracks.first(where: { $0.id == evidence.trackID })?.name ?? evidence.trackID).font(.headline)
                            Text("\(evidence.evidence.rawValue.capitalized) · \(evidence.start.description)–\(evidence.end.description)")
                            if let review = word.matchReviews?.first(where: { $0.observation == evidence }) {
                                Text(review.disposition == .confirmed ? "Match confirmed by editor" : "Match rejected by editor")
                            }
                            if let basis = evidence.basis { Text(basis).foregroundStyle(.secondary) }
                            if let text = evidence.text { Text(text) }
                            if evidence.evidence == .inferred {
                                HStack {
                                    Button("Accept Match") { correct(.matchOverride(trackID: evidence.trackID, accepted: true, observation: .init(evidence)), expecting: read) }
                                    Button("Reject Match") { correct(.matchOverride(trackID: evidence.trackID, accepted: false, observation: .init(evidence)), expecting: read) }
                                }
                            }
                        }
                    }
                    if !word.candidateTrackIDs.isEmpty {
                        Text("Candidate tracks: " + word.candidateTrackIDs.joined(separator: ", "))
                    }
                    ForEach(word.angles, id: \.sourceID) { angle in
                        LabeledContent(displaySource(angle.sourceID), value: (angle.frameTime ?? angle.sourceRange.from).description)
                    }
                }
                .textSelection(.enabled)
                .padding(2)
            }
            .frame(minHeight: 140, idealHeight: 240, maxHeight: 400)
        }
    }

    private func showGaps() {
        guard let index else { return }
        let clock = space
        if clock != .currentCut {
            let requested = revision
            let seek: ((RationalTime) -> Void)? = isMulticam && clock == .group ? { time in
                guard requested == revision else {
                    alert = "The transcript changed. Open coverage again to use the current group clock."
                    return
                }
                multicam.preview.pause()
                multicam.setAssemblyPreview(false)
                multicam.seekGroup(time)
                sheet = nil
            } : nil
            sheet = TranscriptPaneSheet("Transcript Coverage") {
                TranscriptCoverageReview(index: index, space: clock, filter: filter, sourceLabel: displaySource, seek: seek)
            }
            return
        }
        let selectedLane = laneID
        let gaps = index.gaps.filter { selectedLane == nil || $0.laneID == selectedLane }
        sheet = TranscriptPaneSheet("Transcript Coverage") {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(document?.tracks ?? [], id: \.id) { track in
                        let lane = controller.project.transcriptLane(for: track, attachment: selectedAttachment)
                        if selectedLane == nil || lane?.id == selectedLane {
                            LabeledContent {
                                Text(coverageLabel(track.coverage))
                            } label: {
                                HStack {
                                    Text(trackLabel(track))
                                    if let lane { TranscriptLaneChip(label: lane.label, colorSlot: lane.colorSlot) }
                                }
                            }
                        }
                    }
                    if !gaps.isEmpty {
                        Divider()
                        Text("Current Cut").font(.headline)
                        ForEach(Array(gaps.enumerated()), id: \.offset) { row in
                            let gap = row.element
                            Button {
                                if isMulticam { multicam.seekAssembly(at: gap.range.from, scrubbing: false) }
                                else { editor.seek(gap.range.from.seconds) }
                                sheet = nil
                            } label: {
                                let time = timelineTime(gap.range.from.seconds, milliseconds: true)
                                let end = timelineTime(gap.range.to.seconds, milliseconds: true)
                                HStack {
                                    Label("\(time)–\(end) · \(gap.reason.rawValue.capitalized)", systemImage: "waveform")
                                    if let label = gap.laneLabel, let slot = gap.laneColorSlot {
                                        TranscriptLaneChip(label: label, colorSlot: slot)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(2)
            }
            .frame(minHeight: 110, idealHeight: 250, maxHeight: 390)
        }
    }

    private func showEdit(_ action: TranscriptEditRequest.Action, defaultName: String = "") {
        guard let selection else { return }
        let chosenSpace = space
        // The review plans against every clock of this revision. They are built while the
        // options are chosen, so the review does not begin by waiting for them.
        if let index {
            Task { @MainActor in try? await controller.extend(index, with: Set(TranscriptSpace.allCases)) }
        }
        let defaults = sheetDefaults
        sheet = TranscriptPaneSheet(editTitle(action)) {
            TranscriptEditOptionsForm(action: action, queueName: defaultName,
                                      startAngles: action == .switchAngle ? angleChoices(selection.first, edge: .start) : [],
                                      endAngles: action == .switchAngle ? angleChoices(selection.last, edge: .end) : [],
                                      defaults: defaults) {
                name, leading, trailing, retained, startNudge, endNudge, policy, edge, kind, angleID in
                let words = address(selection, in: chosenSpace, kind: kind, leading: leading, trailing: trailing)
                let request = TranscriptEditRequest(action: action, selections: [words], retainedDuration: retained,
                                                    angleID: angleID, name: name, boundaryPolicy: policy, edge: edge,
                                                    startFrameNudge: startNudge,
                                                    endFrameNudge: endNudge)
                try await review(request, name: name)
            }
        }
    }

    private func editTitle(_ action: TranscriptEditRequest.Action) -> String {
        switch action {
        case .split: "Split at Word Edge"
        case .trimStart: "Trim Start"
        case .trimEnd: "Trim End"
        case .delete: "Delete Selected Time"
        case .tighten: "Tighten Pause"
        case .assemble: "Assemble Selects"
        case .insert: "Insert Selects"
        case .replace: "Replace with Selects"
        case .switchAngle: "Switch Camera"
        case .queue: "Queue Excerpt"
        }
    }

    private func review(_ request: TranscriptEditRequest, name: String) async throws {
        try Task.checkCancellation()
        guard let presentingSheetID = sheet?.id else { throw CancellationError() }
        let requested = revision
        let presenting = request.selections.first?.attachmentID ?? selectedAttachment?.id
        let prebuilt = !loadingIndex && index?.attachment?.id == presenting && index?.timelineRevision == requested.timeline ? index : nil
        let work = try controller.preparePlanReview(request, attachmentID: presenting, index: prebuilt)
        let worker = Task.detached(priority: .userInitiated, operation: work)
        let (plan, evidence) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        guard sheet?.id == presentingSheetID else { throw CancellationError() }
        guard requested == revision else {
            throw CutError(code: "stale_transcript_plan", message: "The project changed while the edit was being reviewed.")
        }
        var passages: [TranscriptReviewPassage] = []
        for selection in plan.selections {
            let scoped = selection.attachmentID.flatMap { evidence[$0] }
            let firstPosition = scoped?.position(of: selection.first.id, space: selection.space)
            let lastPosition = scoped?.position(of: selection.last.id, space: selection.space)
            let snippet: [String]
            if let scoped, let firstPosition, let lastPosition, firstPosition <= lastPosition {
                let offset = max(0, firstPosition - 3)
                let count = lastPosition + 4 - offset
                func context(at offset: Int, count: Int) -> [String] {
                    scoped.read(space: selection.space, offset: offset, limit: count).items
                        .filter { selection.space != .source || $0.trackID == selection.first.trackID }
                        .map(\.text)
                }
                if count > 24 {
                    snippet = context(at: offset, count: 12) + ["…"] + context(at: lastPosition - 8, count: 12)
                } else {
                    snippet = context(at: offset, count: count)
                }
            } else {
                snippet = [selection.first.text] + (selection.first.id == selection.last.id ? [] : [selection.last.text])
            }
            let attachment = selection.attachmentID.flatMap { id in
                controller.state.attachments.first { $0.id == id }
            }
            passages.append(.init(attachment: attachment.map(attachmentLabel), space: selection.space,
                                  range: selection.range, adjacent: snippet,
                                  waveform: await activity(for: selection, in: scoped)))
            try Task.checkCancellation()
            guard sheet?.id == presentingSheetID else { throw CancellationError() }
        }
        guard requested == revision else {
            throw CutError(code: "stale_transcript_plan", message: "The project changed while the edit was being reviewed.")
        }
        let attachmentNames = Dictionary(uniqueKeysWithValues: controller.state.attachments.map {
            ($0.id, attachmentLabel($0))
        })
        let occurrenceLabels = plan.affectedOccurrences.map { id in
            guard plan.action == .switchAngle, id.hasPrefix("assembly:"),
                  let index = Int(id.dropFirst("assembly:".count)), let range = multicam.assemblyRange(at: index) else {
                return id
            }
            let group: MulticamRange
            if case .multicam(let result) = plan.snapshot,
               let at = plan.boundaries.first(where: { $0.space == .group })?.resolved {
                let next = result.switches.first(where: { $0.at > at })?.at ?? result.range.to
                group = MulticamRange(from: max(range.from, at), to: min(range.to, next))
            } else {
                group = range
            }
            let output = multicam.assemblyStart(at: index)
            let cutFrom = timelineTime(output.seconds + group.from.seconds - range.from.seconds, milliseconds: true)
            let cutTo = timelineTime(output.seconds + group.to.seconds - range.from.seconds, milliseconds: true)
            let from = timelineTime(group.from.seconds, milliseconds: true)
            let to = timelineTime(group.to.seconds, milliseconds: true)
            return "Occurrence \(index + 1) · Cut \(cutFrom)–\(cutTo) · Group \(from)–\(to)"
        }
        let next = TranscriptPaneSheet(editTitle(plan.action), actionTitle: plan.action == .queue ? "Add to Export Queue" : "Apply",
                                    actionIdentifier: "transcript.apply", action: {
            if plan.action == .queue {
                _ = try controller.queue(plan, name: name)
                status = "Queued \(name)."
            } else {
                // A plan that already matches the cut adds no undo step. Say so.
                // Applied by hand, so a multicam editor asks before the edit lowers its export tier.
                let commit = try MulticamTierGate.byHand { try controller.apply(plan) }
                status = commit.undo == nil ? "The cut already matches. Nothing changed." : plan.historyAction
            }
            sheet = nil
        }) {
            TranscriptEditReview(plan: plan, passages: passages, attachmentNames: attachmentNames, occurrenceLabels: occurrenceLabels)
        }
        pendingSheet = next
        sheet = nil
    }

    private func activity(for resolved: TranscriptResolvedSelection, in index: TranscriptIndex?) async -> [Double] {
        guard resolved.first.trackID == resolved.last.trackID,
              resolved.first.binding == resolved.last.binding,
              let first = resolved.first.sourceRange, let last = resolved.last.sourceRange else { return [] }
        let from = resolved.kind == .gap ? first.to : first.from
        let to = resolved.kind == .gap ? last.from : last.to
        guard from < to else { return [] }
        if let track = index?.document.tracks.first(where: { $0.id == resolved.first.trackID }),
           let origin = try? (index?.attachment?.importOrigin ?? .zero).adding(resolved.first.binding?.offset ?? .zero),
           let rawFrom = try? from.subtracting(origin), let rawTo = try? to.subtracting(origin) {
            let frames = track.activity.filter { $0.start < rawTo && $0.end > rawFrom }
            if !frames.isEmpty {
                let step = max(1, (frames.count + 179) / 180)
                return stride(from: 0, to: frames.count, by: step).map { start in
                    frames[start..<min(start + step, frames.count)].map(\.level).max() ?? 0
                }
            }
        }
        guard let binding = resolved.first.binding else { return [] }
        let media: MediaInfo?
        let lower: Double
        let upper: Double
        if let source = binding.sourceID {
            media = multicam.media[source]
            lower = from.seconds
            upper = to.seconds
        } else if let file = binding.file, let available = try? editor.transcriptMediaInfo(for: file) {
            media = available
            lower = from.seconds - available.multicamSourceOffset.seconds
            upper = to.seconds - available.multicamSourceOffset.seconds
        } else {
            return []
        }
        guard let media, let ordinal = media.streams.filter({ $0.kind == "audio" }).firstIndex(where: {
            $0.index == binding.streamIndex
        }) else { return [] }
        let range = max(0, lower)..<max(0, upper)
        guard !range.isEmpty else { return [] }
        let token = EditCancellation()
        let samples = Task.detached(priority: .userInitiated) {
            var result: [Double] = []
            SparseWaveform.sample(media: media, ordinal: ordinal, range: range, token: token) { waveform in
                result = waveform.peaks.map { Double($0 ?? 0) }
            }
            return result
        }
        return await withTaskCancellationHandler {
            await samples.value
        } onCancel: {
            token.cancel()
        }
    }

    private func selectedText() -> String {
        guard let selected = selection, let index else { return "" }
        return transcriptWording(transcriptWords(from: selected.first, through: selected.last, in: index, space: space))
    }

    private func copyQuote() {
        guard let selection else { return }
        let first = selection.first
        let last = selection.last
        let text = selectedText()
        let reference = [speakerName(first.speakerID), first.sourceID.map(displaySource) ?? first.file.map(displaySource),
                         first.streamIndex.map { "stream \($0)" },
                         "\(space.label) \(first.range.from)–\(last.range.to)",
                         first.assemblyIndex.map { "occurrence \($0 + 1)" }, "word \(first.wordID)"].compactMap { $0 }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString([text, reference.joined(separator: " · ")].joined(separator: "\n"), forType: .string)
        status = "Copied quote and references."
    }

    private func showTextCorrection() {
        guard selection != nil else { return }
        showNamedChange("Correct Text", starting: selectedText()) { .replaceText(text: $0) }
    }

    private func showRenameSpeaker() {
        guard let speaker = selection?.first.speakerID else { return }
        showNamedChange("Rename Speaker", starting: speakerName(speaker)) { .renameSpeaker(speakerID: speaker, name: $0) }
    }

    private func showNamedChange(_ title: String, starting: String = "", gap: Bool = false,
                                 transform: @escaping (String) -> TranscriptAuthoredChange) {
        guard let selection else { return }
        let subject = address(selection, in: space, kind: gap ? .gap : .phrase)
        let attachment = attachmentID
        // The sheet can stay open while a job or another client replaces what was selected.
        let read = try? controller.editRevision(attachmentID: attachment ?? subject.attachmentID)
        // The record is anchored to Source words, which are built while the sheet is filled in.
        withSource {}
        sheet = TranscriptPaneSheet(title) {
            TranscriptTextForm(label: title == "Correct Text" ? "Corrected text" : "Name", initial: starting) { value in
                _ = try controller.correct(transform(value), selection: subject, attachmentID: attachment, expecting: read)
                sheet = nil
                status = title
            }
        }
    }

    private func correct(_ change: TranscriptAuthoredChange, anchored: Bool = true,
                         expecting read: TranscriptEditRevision? = nil) {
        let subject = anchored ? selection.map { address($0, in: space) } : nil
        let attachment = subject?.attachmentID ?? attachmentID
        withSource {
            perform {
                _ = try controller.correct(change, selection: subject, attachmentID: attachment, expecting: read)
                sheet = nil
                status = "Saved transcript correction."
            }
        }
    }

    /// Runs an action that reads Source words once the reader's index has built them. The
    /// reader holds only the clocks it shows, and building another belongs off the main thread.
    private func withSource(_ action: @escaping () -> Void) {
        guard let index, !index.holds([.source]) else { return action() }
        Task { @MainActor in
            // An index that cannot build Source leaves the action to report why.
            try? await controller.extend(index, with: [.source])
            action()
        }
    }

    private func playContext() {
        guard let selection else { return }
        playContext(selection, in: space)
    }

    private func stopContextPlayback() {
        guard let contextPlayback else { return }
        contextPlayback.cancel()
        self.contextPlayback = nil
        if isMulticam { multicam.preview.pause() }
        else { editor.preview.pause() }
    }

    private func playContext(_ selection: TranscriptTimeSelection, in clock: TranscriptSpace) {
        stopContextPlayback()
        perform {
            if clock == .source {
                try controller.auditionSource(selection.first, through: selection.last)
                return
            }
            let lead = RationalTime(numerator: 3, denominator: 4)
            let tail = RationalTime(numerator: 5, denominator: 4)
            try controller.seek(selection.first, space: clock, attachmentID: selection.first.attachmentID)
            let origin = clock == .group ? multicam.project?.range.from ?? .zero : .zero
            let beginning = max(origin, try selection.first.range.from.subtracting(lead))
            let requestedEnd = try max(selection.first.range.to, selection.last.range.to).adding(tail)
            if isMulticam {
                let preview = multicam.preview
                if clock == .group {
                    multicam.seekGroup(beginning)
                } else {
                    multicam.seekAssembly(at: beginning, scrubbing: false)
                }
                let end = min(preview.duration, try requestedEnd.subtracting(origin))
                guard preview.time < end else { return }
                contextPlayback = preview.$time.dropFirst().filter { $0 >= end }.first()
                    .receive(on: DispatchQueue.main).sink { _ in stopContextPlayback() }
                preview.togglePlayback()
            } else {
                editor.seek(beginning.seconds)
                let preview = editor.preview
                let end = min(editor.duration, requestedEnd.seconds)
                guard preview.time < end else { return }
                contextPlayback = preview.$time.dropFirst().filter { $0 >= end }.first()
                    .receive(on: DispatchQueue.main).sink { _ in stopContextPlayback() }
                preview.togglePlayback()
            }
        }
    }

    private func expand(_ type: TranscriptSelectionExpansion) {
        guard let selection, let index,
              let expanded = type.endpoints(from: selection.first, to: selection.last, in: index, space: space) else { return }
        let pair = TranscriptTimeSelection(first: expanded.first, last: expanded.last)
        if let position = readerPosition(pair.first) {
            scrollRequest = .init(word: position)
            selectionStart = pair.first
            selectionEnd = pair.last
        } else {
            reveal(pair, in: space)
        }
    }
}

extension TranscriptSpace {
    var label: String {
        switch self {
        case .source: "Source"
        case .group: "Group"
        case .currentCut: "Current Cut"
        }
    }
}

extension TranscriptPane {
    @ViewBuilder
    private var jobStatus: some View {
        if let job = controller.job {
            let tracks = job.sessions.flatMap(\.tracks).filter(\.recognize)
            let processed = tracks.filter { [.recognized, .cached, .failed].contains($0.state) }.count
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label(jobLabel(job.state), systemImage: job.state == .completed ? "checkmark.circle" : "waveform.badge.mic")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("transcript.job.status")
                    Spacer(minLength: 0)
                    if !tracks.isEmpty {
                        iconButton("Track Progress…", symbol: "list.bullet.rectangle", action: showJobs)
                            .help("Track progress")
                    }
                    if controller.activeJobID != nil {
                        Button("Cancel") { perform { try controller.cancel(job.id) } }
                            .accessibilityIdentifier("transcript.job.cancel")
                    } else if [.failed, .partial, .cancelled, .interrupted, .stale].contains(job.state) {
                        Button("Retry…") { showRetry(job) }
                            .accessibilityIdentifier("transcript.job.retry")
                    }
                }
                if controller.activeJobID != nil {
                    if !tracks.isEmpty {
                        ProgressView(value: Double(processed), total: Double(tracks.count))
                            .labelsHidden()
                            .accessibilityLabel("Streams processed")
                        Text(tracks.count == 1 ? "\(processed) of 1 stream processed" : "\(processed) of \(tracks.count) streams processed")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    // A long recording is one stream for a long time. Show what it is doing.
                    if index != nil, let working = tracks.first(where: { [.pending, .staged].contains($0.state) && $0.message != nil }),
                       let phase = working.message {
                        Text("\(working.name): \(phase)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                            .accessibilityIdentifier("transcript.job.track")
                    }
                }
                if let message = controller.jobError ?? job.message {
                    Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
        } else if let active = controller.activeJobID {
            HStack {
                ProgressView("Preparing transcript…").controlSize(.small)
                Spacer()
                Button("Cancel") { cancelPreparingJob(active) }
                    .accessibilityIdentifier("transcript.job.cancel")
            }
            .padding(8)
        } else if let error = controller.jobError {
            Label(error, systemImage: "exclamationmark.triangle").font(.caption).padding(8)
        }
    }

    private func reconcileTranscript(_ attachmentID: String) {
        perform { try controller.reconcile(attachmentID: attachmentID) }
    }

    private func cancelPreparingJob(_ id: UUID) {
        do { _ = try controller.cancel(id) }
        catch let error as CutError where error.code == "unknown_transcript_job" && controller.activeJobID == id {
            // The token has already been signalled and the durable record is still being created.
        } catch {
            alert = error.localizedDescription
        }
    }

    private func jobLabel(_ status: TranscriptJobState) -> String {
        switch status {
        case .preparing, .prepared: "Preparing Audio"
        case .running: "Transcribing"
        case .completed: "Transcription Complete"
        case .partial: "Transcription Partially Complete"
        case .failed: "Transcription Failed"
        case .cancelled: "Transcription Cancelled"
        case .interrupted: "Transcription Interrupted"
        case .stale: "Alignment Out of Date"
        }
    }

    private func showSetup() { showSetup(targets: []) }

    private func showSetup(targets: Set<TranscriptSetupTarget> = [],
                           sourceRanges: [String: MulticamRange] = [:],
                           status: String? = nil) {
        let defaults = sheetDefaults
        if let status { self.status = status }
        sheet = TranscriptPaneSheet("Transcribe Audio", contentHasActions: true) {
            TranscriptJobSetup(controller: controller, targets: targets, defaults: defaults) { options, download in
                _ = try controller.start(options: options, download: download, sourceRanges: sourceRanges)
                sheet = nil
            }
        }
    }

    private func showRetry(_ job: TranscriptJobRecord) {
        let downloads = sheetDefaults.downloadsModels
        sheet = TranscriptPaneSheet("Retry Transcription", contentHasActions: true) {
            TranscriptRetryForm(message: job.message ?? controller.jobError, downloadsModels: downloads) { download in
                try controller.retry(job.id, download: download)
                sheet = nil
            }
        }
    }

    private func showJobs() {
        perform {
            let jobs = try controller.jobs()
            sheet = TranscriptPaneSheet("Transcription Jobs") {
                TranscriptJobList(controller: controller, stored: jobs, label: jobLabel, retry: showRetry)
            }
        }
    }
}

/// The jobs sheet while it is open. A sheet's content is built once, so the list watches
/// the controller itself for the running job's track states and messages.
struct TranscriptJobList: View {
    @ObservedObject var controller: LiveTranscriptController
    let stored: [TranscriptJobRecord]
    @State private var expandedJobs: [UUID: Bool] = [:]
    let label: (TranscriptJobState) -> String
    let retry: (TranscriptJobRecord) -> Void

    /// The stored jobs with the running job's latest record in place of its stored one.
    static func current(_ stored: [TranscriptJobRecord], live: TranscriptJobRecord?) -> [TranscriptJobRecord] {
        guard let live else { return stored }
        var jobs = stored
        if let replacing = jobs.firstIndex(where: { $0.id == live.id }) { jobs[replacing] = live }
        else { jobs.insert(live, at: 0) }
        return jobs
    }

    var body: some View {
        let jobs = Self.current(stored, live: controller.job)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if jobs.isEmpty { Text("This project has no transcription jobs.").foregroundStyle(.secondary) }
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 7) {
                        DisclosureGroup(isExpanded: Binding(
                            get: { expandedJobs[job.id] ?? (controller.activeJobID == job.id) },
                            set: { expandedJobs[job.id] = $0 }
                        )) {
                            ForEach(job.sessions.flatMap(\.tracks)) { track in
                                VStack(alignment: .leading, spacing: 3) {
                                    LabeledContent(track.name, value: track.state.rawValue.replacingOccurrences(of: "_", with: " ").capitalized)
                                        .font(.callout)
                                    if let message = track.message {
                                        Text(message).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        } label: {
                            LabeledContent {
                                Text(job.updatedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            } label: {
                                Text(label(job.state)).fontWeight(.medium)
                            }
                        }
                        ForEach(job.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle").font(.caption)
                        }
                        if controller.activeJobID == nil, [.failed, .partial, .cancelled, .interrupted, .stale].contains(job.state) {
                            Button("Retry…") { retry(job) }
                        }
                    }
                    Divider()
                }
            }
            .padding(2)
        }
        .frame(minHeight: 100, idealHeight: 290, maxHeight: 450)
    }
}

extension TranscriptPane {
    private func projectTranscriptWork() throws -> [TranscriptIndexWork] {
        try controller.state.attachments.map { attachment in
            TranscriptIndexWork(attachmentID: attachment.id, label: attachmentLabel(attachment),
                                load: try controller.prepareIndex(attachmentID: attachment.id))
        }
    }

    private var cutPlayhead: RationalTime? {
        if isMulticam { return multicam.assemblyPreview ? multicam.preview.currentTime() : nil }
        return timelineRationalTime(editor.playhead)
    }

    private func showEditorial(_ mode: TranscriptEditorialMode) {
        perform {
            let jobs = try projectTranscriptWork()
            let labels = Dictionary(uniqueKeysWithValues: jobs.map { ($0.attachmentID, $0.label) })
            let clock = space
            let current = selection.map { address($0, in: clock) }
            let playhead = cutPlayhead
            let startingText = query.isEmpty ? selectedText() : query
            let defaults = sheetDefaults
            sheet = TranscriptPaneSheet(mode.title) {
                TranscriptProjectIndexes(jobs: jobs) { indexes in
                    TranscriptEditorialForm(mode: mode, indexes: indexes, attachmentLabels: labels, space: clock,
                                            startingText: startingText, playhead: playhead,
                                            hasTarget: current != nil, play: { take in
                        guard let pair = passage(take) else { return }
                        playContext(pair, in: clock)
                    }, select: { take in
                        guard let pair = passage(take) else { return }
                        reveal(pair, in: clock)
                        sheet = nil
                    }, save: { take, name in
                        guard let pair = passage(take) else { throw unresolvedSelect() }
                        let location = address(pair, in: clock)
                        _ = try controller.correct(.namedSelect(name: name), selection: location, attachmentID: location.attachmentID)
                    }, addToOrdered: { take in
                        guard let pair = passage(take),
                              let index = indexes.first(where: { $0.attachment?.id == pair.first.attachmentID }) else { return }
                        appendOrdered(pair, in: clock, index: index)
                    }, defaults: defaults, review: { action, takes, policy in
                        let selections = try takes.map { take in
                            guard let pair = passage(take) else { throw unresolvedSelect() }
                            return address(pair, in: clock)
                        }
                        let request = TranscriptEditRequest(action: action, selections: selections, target: current,
                                                            position: playhead, boundaryPolicy: policy)
                        try await review(request, name: "")
                    })
                }
            }
        }
    }

    private func passage(_ take: TranscriptTake) -> TranscriptTimeSelection? {
        guard let first = take.words.first, let last = take.words.last else { return nil }
        return .init(first: first, last: last)
    }

    private func unresolvedSelect() -> CutError {
        CutError(code: "unresolved_transcript_select", message: "One or more passages cannot be located. Review their source attachments before continuing.")
    }

    private func showAuthored() {
        perform {
            let jobs = try projectTranscriptWork()
            let labels = Dictionary(uniqueKeysWithValues: jobs.map { ($0.attachmentID, $0.label) })
            let saved = controller.state.authoring
            let target = selection.map { address($0, in: space) }
            let playhead = cutPlayhead
            let defaults = sheetDefaults
            sheet = TranscriptPaneSheet("Named Selects and Corrections") {
                TranscriptProjectIndexes(jobs: jobs) { indexes in
                    let reviews = indexes.flatMap(\.authoredReview)
                    let byID = Dictionary(uniqueKeysWithValues: reviews.map { ($0.id, $0) })
                    let records = saved.flatMap { record in
                        if let reviewed = byID[record.id] { return [reviewed] }
                        return TranscriptEditorial.review(records: [record], sourceWords: [], attachmentID: record.attachmentID)
                    }
                    TranscriptAuthoredForm(records: records, attachmentLabels: labels, defaults: defaults) { action, records, policy in
                        let selections = try records.flatMap { record in
                            try record.anchors.map { anchor in
                                guard anchor.status == .resolved, let first = anchor.words.first, let last = anchor.words.last else {
                                    throw unresolvedSelect()
                                }
                                return transcriptAddress(from: first, through: last, space: .source, attachment: record.attachmentID)
                            }
                        }
                        guard !selections.isEmpty else { throw unresolvedSelect() }
                        let request = TranscriptEditRequest(action: action, selections: selections, target: target,
                                                            position: playhead, boundaryPolicy: policy)
                        try await review(request, name: "")
                    }
                }
            }
        }
    }
}

extension TranscriptPane {
    private func addToOrderedSelects() {
        guard let selection, let index else { return }
        let clock = space
        withSource { appendOrdered(selection, in: clock, index: index) }
    }

    private func appendOrdered(_ selection: TranscriptTimeSelection, in clock: TranscriptSpace, index: TranscriptIndex) {
        perform {
            guard let attachment = index.attachment else { throw unresolvedSelect() }
            let words = transcriptWords(from: selection.first, through: selection.last, in: index, space: clock)
            guard !words.isEmpty else { throw unresolvedSelect() }
            let first = try TranscriptBasketEndpoint(selection.first, in: index)
            let last = try TranscriptBasketEndpoint(selection.last, in: index)
            let originalTerms = words.flatMap { TranscriptEditorial.terms($0.originalText) }
            basket.items.append(.init(title: transcriptWording(words), source: attachmentLabel(attachment), attachmentID: attachment.id,
                                      space: clock, first: first, last: last, originalTerms: originalTerms))
            status = "Added to ordered selects."
        }
    }

    private func resolveOrdered(_ items: [TranscriptOrderedSelect]) async throws -> [(TranscriptOrderedSelect, TranscriptIndex, TranscriptWordSelection)] {
        let captured = revision
        let ids = Set(items.map(\.attachmentID))
        let jobs = try projectTranscriptWork().filter { ids.contains($0.attachmentID) }
        let worker = Task.detached(priority: .userInitiated) {
            var indexes: [String: TranscriptIndex] = [:]
            for job in jobs {
                try Task.checkCancellation()
                indexes[job.attachmentID] = try job.load()
            }
            return try items.map { item -> (TranscriptOrderedSelect, TranscriptIndex, TranscriptWordSelection) in
                try Task.checkCancellation()
                guard let index = indexes[item.attachmentID] else {
                    throw CutError(code: "unresolved_transcript_select", message: "The attachment for ‘\(item.title)’ is unavailable.")
                }
                do { return (item, index, try item.resolve(in: index)) }
                catch {
                    throw CutError(code: "unresolved_transcript_select", message: "‘\(item.title)’ could not be resolved. \(error.localizedDescription)")
                }
            }
        }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard captured == revision else {
            throw CutError(code: "stale_transcript_plan", message: "The project changed while the ordered selects were being resolved.")
        }
        return result
    }

    private func showOrderedSelects() {
        let target = selection.map { address($0, in: space) }
        let playhead = cutPlayhead
        let defaults = sheetDefaults
        sheet = TranscriptPaneSheet("Ordered Selects") {
            TranscriptOrderedForm(selects: $basket.items, hasTarget: target != nil, hasPlayhead: playhead != nil, defaults: defaults,
                                  copy: { items in
                let entries = try await resolveOrdered(items)
                let quotes = try entries.map { item, index, location in
                    guard let firstID = location.firstOccurrenceID, let lastID = location.lastOccurrenceID,
                          let first = index.occurrence(id: firstID, space: item.space),
                          let last = index.occurrence(id: lastID, space: item.space) else { throw unresolvedSelect() }
                    let words = transcriptWords(from: first, through: last, in: index, space: item.space)
                    return transcriptWording(words) + "\n" + [item.source, item.space.label + " " + first.range.from.description +
                        "–" + last.range.to.description, first.streamIndex.map { "stream \($0)" },
                        first.assemblyIndex.map { "occurrence \($0 + 1)" }].compactMap { $0 }.joined(separator: " · ")
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(quotes.joined(separator: "\n\n"), forType: .string)
                status = "Copied \(quotes.count) ordered quotes and references."
            }) { action, items, policy, name in
                let resolved = try await resolveOrdered(items)
                let request = TranscriptEditRequest(action: action, selections: resolved.map { $0.2 }, target: target,
                                                    position: playhead, name: name, boundaryPolicy: policy)
                try await review(request, name: name ?? "")
            }
        }
    }
}

extension MulticamEditorModel {
    /// The recording Settings' Source folder starts transcript and caption panels from: the picture on screen at the
    /// playhead, or the first source. A source's file can be relative to the project, so it resolves against the
    /// project, never the working folder.
    var transcriptSourceRecording: URL? {
        guard let project else { return nil }
        let groupTime = groupTime(at: preview.currentTime())
        let source = project.selection(at: groupTime).flatMap { project.pictureSource(for: $0.angle, at: groupTime) }
            ?? project.sources.first
        return source.map { projectMediaURL($0.file) }
    }
}

extension EditorModel {
    /// A project media path as a file URL: a relative path resolves against the saved project, or the untitled draft.
    func projectMediaURL(_ path: String) -> URL {
        ProjectMediaVolume.watchURL(path, relativeTo: projectURL ?? draft.url ?? LiveProjectMediaArchive.untitledURL)
    }

    /// The recording Settings' Source folder starts transcript and caption panels from: the one at the playhead, or the
    /// first clip's, resolved against the project.
    var transcriptSourceRecording: URL? {
        if let sourceID = analysisPlayheadSourceID, let media = analysisSourceMedia[sourceID] { return media.url }
        return sequenceClips.first.map { projectMediaURL($0.file) }
    }
}
