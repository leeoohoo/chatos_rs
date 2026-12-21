import AppKit
import Testing
@testable import ChatOSApp

@MainActor
struct ScreenshotSelectionAdjustmentTests {
    private let display = CGRect(x: 0, y: 0, width: 200, height: 100)
    private let initial = CGRect(x: 20, y: 20, width: 100, height: 60)

    @Test func eachHandleChangesOnlyItsEdges() {
        let cases: [(ScreenshotSelectionDrag.Handle, CGRect)] = [
            (.left, CGRect(x: 30, y: 20, width: 90, height: 60)),
            (.right, CGRect(x: 20, y: 20, width: 110, height: 60)),
            (.top, CGRect(x: 20, y: 20, width: 100, height: 65)),
            (.bottom, CGRect(x: 20, y: 25, width: 100, height: 55)),
            (.topLeft, CGRect(x: 30, y: 20, width: 90, height: 65)),
            (.topRight, CGRect(x: 20, y: 20, width: 110, height: 65)),
            (.bottomLeft, CGRect(x: 30, y: 25, width: 90, height: 55)),
            (.bottomRight, CGRect(x: 20, y: 25, width: 110, height: 55)),
            (.move, CGRect(x: 30, y: 25, width: 100, height: 60))
        ]
        for (handle, expected) in cases {
            let start = handle.center(in: initial)
            #expect(ScreenshotSelectionDrag.handle(at: start, in: initial) == handle)
            let drag = ScreenshotSelectionDrag(handle: handle, start: start, initial: initial)
            let end = CGPoint(x: start.x + 10, y: start.y + 5)
            #expect(drag.rect(at: end, within: display) == expected)
            #expect(drag.rect(at: start, within: display) == initial)
        }
    }

    @Test func boundariesAndMinimumSize() {
        let far = CGPoint(x: 1000, y: 1000)
        let negative = CGPoint(x: -1000, y: -1000)
        let move = ScreenshotSelectionDrag(handle: .move, start: .zero, initial: initial)
        #expect(move.rect(at: far, within: display) == CGRect(x: 100, y: 40, width: 100, height: 60))
        #expect(move.rect(at: negative, within: display) == CGRect(origin: .zero, size: initial.size))
        let shrink = ScreenshotSelectionDrag(handle: .topRight, start: .zero, initial: initial)
        let tiny = shrink.rect(at: negative, within: display)
        #expect(tiny == CGRect(x: 20, y: 20, width: 4, height: 4))
        #expect(ScreenshotSelectionDrag.handle(at: CGPoint(x: 22, y: 22), in: tiny) == .move)
        #expect(shrink.rect(at: far, within: display) == CGRect(x: 20, y: 20, width: 180, height: 80))
        #expect(ScreenshotSelectionDrag.handle(at: .zero, in: initial) == nil)
    }

    @Test func dragAndDrawingShareTheCanvasWithoutLeakingHandles() throws {
        let view = try makeCanvas()
        let handles = ScreenshotSelectionHandles(canvas: view)
        let panel = NSPanel(contentRect: display, styleMask: .borderless, backing: .buffered, defer: false)
        let content = try #require(panel.contentView)
        content.addSubview(view)
        content.addSubview(handles)
        let start = CGPoint(x: 60, y: 50)
        let end = CGPoint(x: 80, y: 40)
        #expect(content.hitTest(start) === handles)
        var states: [Bool] = []
        handles.onDragStateChanged = { states.append($0) }
        handles.mouseDown(with: try event(.leftMouseDown, at: start, panel: panel))
        handles.mouseDragged(with: try event(.leftMouseDragged, at: end, panel: panel))
        handles.mouseUp(with: try event(.leftMouseUp, at: end, panel: panel))
        #expect(states == [true, false])
        #expect(view.selectionRect == initial.offsetBy(dx: 20, dy: -10))
        #expect(!view.hasAnnotations)
        handles.moveMode = false
        #expect(content.hitTest(start) === view)
        #expect(content.hitTest(view.selectionRect.origin) === handles)
        view.pickPoint = { point in
            #expect(point == CGPoint(x: 40, y: 80))
        }
        view.mouseDown(with: try event(.leftMouseDown, at: start, panel: panel))
        #expect(view.pickPoint == nil)
        let exported = try #require(view.renderedImage())
        #expect(exported.width == 200 && exported.height == 120)
    }

    @Test func retinaCropKeepsMarksAtFrozenScreenPixelsAndSupportsUndo() throws {
        let view = try makeCanvas()
        view.redact([CGRect(x: 40, y: 20, width: 20, height: 20)])
        view.selectionRect = CGRect(x: 30, y: 15, width: 75, height: 42)
        let output = try #require(view.renderedImage())
        #expect(output.width == 150 && output.height == 84)
        // The mask is centered at (90, 70) in bottom-left display pixels.
        #expect(try color(output, x: 30, y: 40).redComponent < 0.1)
        #expect(try color(output, x: 50, y: 30).redComponent > 0.9)
        view.selectionRect = CGRect(x: 140, y: 29, width: 50, height: 28)
        let elsewhere = try #require(view.renderedImage())
        #expect(elsewhere.width == 100 && elsewhere.height == 56)
        #expect(try color(elsewhere, x: 30, y: 40).blueComponent > 0.9)
        view.selectionRect = initial
        view.undo()
        #expect(try color(view.renderedImage(), x: 50, y: 30).redComponent > 0.9)
        view.redo()
        #expect(try color(view.renderedImage(), x: 50, y: 30).redComponent < 0.1)
    }

    @Test func expandingRevealsOriginalPixelsWithCorrectVerticalOrientation() throws {
        let view = try makeCanvas()
        view.selectionRect = CGRect(x: 80, y: 20, width: 100, height: 60)
        let image = try #require(view.renderedImage())
        #expect(try color(image, x: 10, y: 10).redComponent > 0.9)
        #expect(try color(image, x: 175, y: 10).blueComponent > 0.9)
        #expect(try color(image, x: 175, y: 110).greenComponent > 0.9)
    }

    @Test func longScreenshotUsesAdjustedTopLeftCoordinatesOnEachDisplay() throws {
        try #require(!NSScreen.screens.isEmpty)
        for screen in NSScreen.screens {
            let context = try #require(CGContext(data: nil, width: Int(screen.frame.width),
                height: Int(screen.frame.height), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let frozen = try #require(context.makeImage())
            let selection = try #require(ScreenSelection.make(
                screen: screen, displayID: 42, frozenImage: frozen,
                globalRect: initial.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
            ))
            let next = CGRect(x: 72, y: 36, width: 180, height: 96)
            let adjusted = try #require(selection.adjusted(to: next))
            #expect(adjusted.localRect == next)
            #expect(adjusted.captureRegion.displayID == 42)
            #expect(adjusted.captureRegion.sourceRect == CGRect(x: 72, y: screen.frame.height - 132, width: 180, height: 96))
            #expect(adjusted.captureRegion.outputSize.width == 180 * screen.backingScaleFactor)
            #expect(adjusted.captureRegion.outputSize.height == 96 * screen.backingScaleFactor)
            #expect(adjusted.image.width == 180 && adjusted.image.height == 96)
        }
    }

    private func makeCanvas() throws -> ScreenshotAnnotationView {
        let context = try #require(CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8,
            bytesPerRow: 1600, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 200))
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x: 240, y: 0, width: 160, height: 140))
        context.setFillColor(NSColor.green.cgColor)
        context.fill(CGRect(x: 240, y: 140, width: 160, height: 60))
        let image = try #require(context.makeImage())
        let view = ScreenshotAnnotationView(image: image)
        view.frame = display
        view.selectionRect = initial
        return view
    }

    private func color(_ image: CGImage?, x: Int, y: Int) throws -> NSColor {
        let source = try #require(image)
        let bitmap = NSBitmapImageRep(cgImage: source)
        return try #require(bitmap.colorAt(x: x, y: source.height - 1 - y)?.usingColorSpace(.sRGB))
    }

    private func event(_ type: NSEvent.EventType, at point: CGPoint, panel: NSPanel) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                       windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                       clickCount: 1, pressure: 1))
    }
}
