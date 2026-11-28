import Foundation

/// A bounded recognition request keyed by source file. Values use source-clock time.
public struct TranscriptEnsureRequest: Codable, Equatable, Sendable {
    public var sourceRanges: [String: MulticamRange]
    public var options: TranscriptJobOptions

    public init(sourceRanges: [String: MulticamRange], options: TranscriptJobOptions = .init()) {
        self.sourceRanges = sourceRanges
        self.options = options
    }
}

public struct TranscriptEnsureResult: Codable, Equatable, Sendable {
    public let jobID: UUID
    public let state: TranscriptJobState
    public let sourceRanges: [String: MulticamRange]

    public init(jobID: UUID, state: TranscriptJobState, sourceRanges: [String: MulticamRange]) {
        self.jobID = jobID
        self.state = state
        self.sourceRanges = sourceRanges
    }
}

extension TranscriptJobStore {
    /// Prepares bounded recognition using the existing durable job store. Callers use
    /// `run(_:)` to launch the prepared job, preserving the normal cancellation and retry path.
    @discardableResult
    public func ensureTranscribed(project: CutProject, documentID: String, relativeTo location: URL? = nil,
                                  request: TranscriptEnsureRequest, operationID: UUID = UUID(),
                                  policy: TranscriptJobPolicy = .reuse,
                                  cancelled: @escaping @Sendable () -> Bool = { false },
                                  progress: (TranscriptJobRecord) -> Void = { _ in }) throws -> TranscriptEnsureResult {
        let record = try prepare(project: project, documentID: documentID, relativeTo: location,
                                 options: request.options, operationID: operationID, policy: policy,
                                 sourceRanges: request.sourceRanges, cancelled: cancelled, progress: progress)
        return TranscriptEnsureResult(jobID: record.id, state: record.state, sourceRanges: request.sourceRanges)
    }
}
