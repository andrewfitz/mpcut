import XCTest
@testable import MPCutCore

final class TranscriptRangeResolverTests: XCTestCase {
    private func t(_ value: Int64) -> RationalTime { .init(numerator: value) }

    func testResolvesTrimmedClipsIntoSourceAndTimelineRanges() throws {
        let project = CutProject.sequence([
            .init(id: "first", file: "a.mov", from: t(10), to: t(20), audioTrack: 1),
            .init(id: "second", file: "b.mov", from: t(3), to: t(13), audioTrack: 2)
        ])

        let segments = try TranscriptRangeResolver.resolve(.init(from: t(5), to: t(15)), in: project)
        XCTAssertEqual(segments.map(\.clipID), ["first", "second"])
        XCTAssertEqual(segments.map(\.timelineRange), [.init(from: t(5), to: t(10)), .init(from: t(10), to: t(15))])
        XCTAssertEqual(segments.map(\.sourceRange), [.init(from: t(15), to: t(20)), .init(from: t(3), to: t(8))])
        XCTAssertEqual(segments.map(\.audioStreamIndex), [1, 2])
    }

    func testSkipsStillIntervalsAndPreservesRepeatedSourceOccurrences() throws {
        let still = StillInsert(id: "card", assetID: "asset", duration: t(2), cadence: t(1))
        let project = CutProject.stillSequence(.init(items: [
            .source(.init(id: "one", file: "a.mov", from: .zero, to: t(4))),
            .still(still),
            .source(.init(id: "two", file: "a.mov", from: t(20), to: t(24)))
        ]))

        let segments = try TranscriptRangeResolver.resolve(.init(from: t(1), to: t(7)), in: project)
        XCTAssertEqual(segments.map(\.clipID), ["one", "two"])
        XCTAssertEqual(segments.map(\.sourceRange), [.init(from: t(1), to: t(4)), .init(from: t(20), to: t(21))])
    }

    func testRejectsInvalidOrMulticamRanges() {
        XCTAssertThrowsError(try TranscriptRangeResolver.resolve(.init(from: .zero, to: .zero), in: .sequence([])))
        let multicam = MulticamProject(referenceAngle: "", range: .init(from: .zero, to: t(1)),
                                       angles: [], audio: .none, switches: [])
        XCTAssertThrowsError(try TranscriptRangeResolver.resolve(.init(from: .zero, to: t(1)), in: .multicam(multicam)))
    }

    func testRejectsRangesPastTheSequenceEndAndReturnsNoAudioForStillOnlyRange() throws {
        let still = StillInsert(id: "card", assetID: "asset", duration: t(2), cadence: t(1))
        let project = CutProject.stillSequence(.init(items: [.still(still)]))

        XCTAssertEqual(try TranscriptRangeResolver.resolve(.init(from: .zero, to: t(2)), in: project), [])
        XCTAssertThrowsError(try TranscriptRangeResolver.resolve(.init(from: t(1), to: t(3)), in: project))
    }
}
