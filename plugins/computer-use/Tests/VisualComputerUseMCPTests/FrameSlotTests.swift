import Testing
@testable import VisualComputerUseMCP

@Test func lateCallbacksCannotTurnOldPixelsIntoActionFeedback() {
    var frames = FrameSlot<Int>()
    // A queued callback can begin before an input with displayTime in the future.
    frames.offer(1, displayed: 105, callback: 98)
    #expect(frames.take(after: 100) == nil)
    // An older frame may only reach the capture callback after dispatch.
    frames.offer(2, displayed: 195, callback: 207)
    #expect(frames.take(after: 200) == nil)
    frames.offer(3, displayed: 210, callback: 210)
    #expect(frames.take(after: 210) == nil)
    frames.offer(4, displayed: 240, callback: 242)
    #expect(frames.take(after: 230) == 4)
    #expect(frames.take(after: 230) == nil)
}

@Test func slowReaderOnlySeesNewestFrameAndOldSessionsCannotPublish() {
    var frames = FrameSlot<Int>()
    for n in 1...100 {
        frames.offer(n, displayed: UInt64(n), callback: UInt64(n + 2))
    }
    frames.offer(30, displayed: 30, callback: 103)
    #expect(frames.take(after: 90) == 100)
    frames.offer(90, displayed: 90, callback: 104)
    #expect(frames.take(after: 80) == nil)
    frames.offer(110, displayed: 110, callback: 109)
    frames.close()
    frames.offer(115, displayed: 115, callback: 116)
    #expect(frames.take(after: 100) == nil)
}
