import Foundation

/// A source occurrence produced by resolving a current-timeline range.
public struct TranscriptSourceSegment: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public let clipID: String?
    public let sourceID: String?
    public let file: String
    public let timelineRange: MulticamRange
    public let sourceRange: MulticamRange
    public let audioStreamIndex: Int?
    public let channel: Int?

    public init(id: String, clipID: String? = nil, sourceID: String? = nil, file: String,
                timelineRange: MulticamRange, sourceRange: MulticamRange,
                audioStreamIndex: Int? = nil, channel: Int? = nil) {
        self.id = id
        self.clipID = clipID
        self.sourceID = sourceID
        self.file = file
        self.timelineRange = timelineRange
        self.sourceRange = sourceRange
        self.audioStreamIndex = audioStreamIndex
        self.channel = channel
    }
}

public enum TranscriptRangeResolver {
    /// Resolves a current-timeline range into source occurrences. Still
    /// inserts contribute no audio segment. Multicam timelines require a
    /// group-aware resolver and are rejected rather than choosing one source.
    public static func resolve(_ range: MulticamRange, in project: CutProject) throws -> [TranscriptSourceSegment] {
        guard range.from >= .zero, range.from < range.to else {
            throw transcriptError("The transcript range must have a positive duration.")
        }
        guard let items = project.sequenceItems else {
            throw transcriptError("A multicam timeline needs a group-aware transcript range resolver.")
        }

        var cursor = RationalTime.zero
        var segments: [TranscriptSourceSegment] = []
        for (index, item) in items.enumerated() {
            let duration: RationalTime
            switch item {
            case .source(let clip):
                duration = try clip.to.subtracting(clip.from)
                let output = MulticamRange(from: cursor, to: try cursor.adding(duration))
                let from = max(output.from, range.from)
                let to = min(output.to, range.to)
                if from < to {
                    let timelineRange = MulticamRange(from: from, to: to)
                    let sourceFrom = try clip.from.adding(from.subtracting(output.from))
                    let sourceTo = try sourceFrom.adding(to.subtracting(from))
                    segments.append(.init(id: "\(clip.id)#\(index)", clipID: clip.id,
                                          file: clip.file, timelineRange: timelineRange,
                                          sourceRange: .init(from: sourceFrom, to: sourceTo),
                                          audioStreamIndex: clip.audioTrack))
                }
            case .still(let still):
                duration = still.duration
            }
            cursor = try cursor.adding(duration)
        }
        guard range.to <= cursor else {
            throw transcriptError("The transcript range lies outside the current timeline.")
        }
        return segments
    }
}
