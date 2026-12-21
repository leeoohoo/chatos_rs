@testable import ChatOSConnector
import CoreMedia
import Testing

struct ScreenRecordingTimelineTests {
    @Test func pausesRemoveTimeAndDropLateSamplesFromBothTracks() {
        var timeline = RecordingTimeline()
        func t(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 1) }
        timeline.setPaused(true, at: t(2))
        #expect(!timeline.accepts(t(3)))
        timeline.setPaused(true, at: t(4))
        timeline.setPaused(false, at: t(6))
        #expect(!timeline.accepts(t(5)))
        #expect(timeline.accepts(t(6)))
        #expect(t(6) - timeline.offset == t(2))
        timeline.setPaused(true, at: t(7))
        timeline.setPaused(false, at: t(12))
        #expect(t(13) - timeline.offset == t(4))
        #expect(RecordingQuality.compact.bitRate(pixels: 1_000_000) < RecordingQuality.high.bitRate(pixels: 1_000_000))
    }
}
