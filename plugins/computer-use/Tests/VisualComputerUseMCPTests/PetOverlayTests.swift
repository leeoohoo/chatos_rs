@preconcurrency import AppKit
@preconcurrency import ScreenCaptureKit
import Testing
@testable import VisualComputerUseMCP

@Test func onlyChatOSPetAndCompactBubblesAreExcluded() {
    let floating = Int(CGWindowLevelForKey(.floatingWindow))
    func matches(_ title: String?, _ owner: String? = PetOverlay.bundle,
                 layer: Int = floating, width: CGFloat = 310, height: CGFloat = 112) -> Bool {
        PetOverlay.matches(owner: owner, title: title, layer: layer, size: CGSize(width: width, height: height))
    }
    #expect(matches("ChatOS Pet", width: 152, height: 152))
    for title in ["ChatOS Activity", "ChatOS Running Tasks"] {
        #expect(matches(title, layer: floating + 1))
        #expect(!matches(title, layer: floating + 1, width: 400, height: 360))
        #expect(!matches(title, width: 310, height: 300))
        #expect(!matches(title, "com.other.application"))
    }
    for title in ["ChatOS", "ChatOS Pet 2", "ChatOS Quick Chat", "ChatOS Quick Chat Input", "ChatOS File Workbench"] {
        #expect(!matches(title))
    }
    #expect(!matches(nil))
    #expect(!matches("ChatOS Pet", nil))
    #expect(!matches("ChatOS Pet", "com.google.Chrome"))
    #expect(!matches("ChatOS Pet", layer: 0))
}

@Test func petInterceptionUsesCurrentGlobalBounds() throws {
    let point = PointDTO(x: -920, y: 123)
    func window(_ x: CGFloat, _ title: String) -> [String: Any] {
        [kCGWindowOwnerPID as String: 27,
         kCGWindowLayer as String: Int(CGWindowLevelForKey(.floatingWindow)),
         kCGWindowBounds as String: CGRect(x: x, y: 100, width: 310, height: 112).dictionaryRepresentation,
         kCGWindowName as String: title]
    }
    for title in ["ChatOS Pet", "ChatOS Activity", "ChatOS Running Tasks"] {
        try PetOverlay.validate(point, windows: [window(-900, title)]) { _ in PetOverlay.bundle }
        let moved = window(-930, title)
        try PetOverlay.validate(point, windows: [moved]) { _ in "other.app" }
        #expect(throws: VisualComputerUseError.self) {
            try PetOverlay.validate(point, windows: [moved]) { $0 == 27 ? PetOverlay.bundle : nil }
        }
    }
}

// Optional read-only comparison on a Mac with an already-visible desktop pet.
// No input, no permission prompt, no image output, no files.
@Test(.enabled(if: ProcessInfo.processInfo.environment["COMPUTER_USE_TEST_PET"] == "1"))
func livePetCaptureExcludesOnlyTheFloatingSurface() async throws {
    guard #available(macOS 14, *), CGPreflightScreenCaptureAccess() else {
        Issue.record("Requires existing screen capture access on macOS 14 or newer.")
        return
    }
    let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let pet = try #require(shareable.windows.first { $0.title == "ChatOS Pet" && PetOverlay.excluded($0) })
    let display = try #require(shareable.displays.first { $0.frame.contains(pet.frame) })
    let rect = pet.frame
    let center = PointDTO(x: rect.midX, y: rect.midY)
    #expect(throws: VisualComputerUseError.self) {
        try ComputerController.validatePointer(center, windows: ComputerController.onScreenWindows())
    }
    let baseline = SCStreamConfiguration()
    baseline.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    baseline.width = Int(rect.width)
    baseline.height = Int(rect.height)
    baseline.showsCursor = false
    let withPet = try await SCScreenshotManager.captureImage(
        contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: baseline
    )
    let controller = ComputerController()
    let region = RectDTO(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)
    let options = ComputerController.ObservationOptions(displayID: display.displayID, region: region,
        maxImageWidth: Int(rect.width), format: .png, jpegQuality: 1, waitForText: nil)
    func read(_ live: Bool) async throws -> CGImage {
        let result = try await controller.observe(options: options, toolName: "observe_screen",
                                                  keepLive: live, workflowSample: true)
        return try #require(result.workflowFrame)
    }
    let filtered = try await read(false)
    let sample = try ScreenSample(filtered)
    #expect(try sample.differs(from: ScreenSample(withPet), minimumPixels: 100))
    for _ in 0..<3 {
        try await Task.sleep(for: .milliseconds(220))
        let next = try await read(true)
        #expect(try !sample.differs(from: ScreenSample(next), minimumPixels: 10))
    }
    await controller.idleCapture.stop()
}
