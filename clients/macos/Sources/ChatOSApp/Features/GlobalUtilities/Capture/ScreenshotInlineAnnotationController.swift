import AppKit
import CoreGraphics

@MainActor
final class ScreenshotInlineAnnotationController {
    var onComplete: ((CGImage) -> Void)?
    var onSendToTranslation: ((CGImage) -> Void)?
    var onCancel: (() -> Void)?
    var onRequestLongCapture: ((ScreenSelection) -> Void)?

    private let annotationView: ScreenshotAnnotationView
    private let handles: ScreenshotSelectionHandles
    private var currentRect: CGRect {
        annotationView.selectionRect.offsetBy(dx: selection.screen.frame.minX, dy: selection.screen.frame.minY)
    }
    private let selection: ScreenSelection
    private let isEnglish: Bool
    private var backdropWindows: [NSPanel] = []
    private var canvasWindow: NSPanel?
    private var toolbarWindow: NSPanel?
    private var keyMonitor: Any?
    private var escapeHotKeyMonitor: ScreenshotEscapeHotKeyMonitor?
    private var hasFinished = false
    private weak var toolControl: NSSegmentedControl?
    private weak var undoButton: NSButton?
    private weak var redoButton: NSButton?
    private weak var clearButton: NSButton?
    private weak var longCaptureButton: NSButton?

    init(selection: ScreenSelection, isEnglish: Bool) {
        let canvas = ScreenshotAnnotationView(image: selection.frozenImage)
        canvas.frame = CGRect(origin: .zero, size: selection.screen.frame.size)
        canvas.selectionRect = selection.localRect
        annotationView = canvas
        handles = ScreenshotSelectionHandles(canvas: canvas)
        self.selection = selection
        self.isEnglish = isEnglish
    }

    func present() {
        guard canvasWindow == nil, toolbarWindow == nil else { return }
        presentBackdrops()
        presentCanvas()
        presentToolbar()
        installKeyMonitor()
    }

    func cancel() {
        finish(cancelled: true)
    }

    private func presentBackdrops() {
        for screen in NSScreen.screens where screen != selection.screen {
            let panel = ScreenshotOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            panel.setFrame(screen.frame, display: false)
            let view = ScreenshotBackdropView(
                frame: NSRect(origin: .zero, size: screen.frame.size)
            )
            view.autoresizingMask = [.width, .height]
            view.onCancel = { [weak self] in self?.cancel() }
            panel.contentView = view
            configureOverlayPanel(panel, levelOffset: 0)
            panel.orderFrontRegardless()
            backdropWindows.append(panel)
        }
    }

    private func presentCanvas() {
        let panel = ScreenshotOverlayPanel(
            contentRect: selection.screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: selection.screen
        )
        panel.setFrame(selection.screen.frame, display: false)
        let content = NSView(frame: annotationView.frame)
        content.wantsLayer = true
        content.addSubview(annotationView)
        content.addSubview(handles)
        handles.onCancel = { [weak self] in self?.cancel() }
        handles.canAdjust = { [weak self] in self?.recognition == nil }
        handles.onDragStateChanged = { [weak self] dragging in
            guard let self, let toolbar = self.toolbarWindow else { return }
            if dragging {
                toolbar.orderOut(nil)
            } else {
                toolbar.setFrameOrigin(self.toolbarOrigin(for: toolbar.frame.size))
                toolbar.orderFrontRegardless()
                toolbar.makeKey()
                self.showMoveHint()
            }
        }
        annotationView.onAnnotationsChanged = { [weak self] in
            guard let self else { return }
            self.undoButton?.isEnabled = self.annotationView.canUndo
            self.redoButton?.isEnabled = self.annotationView.canRedo
            self.clearButton?.isEnabled = self.annotationView.hasAnnotations
            self.longCaptureButton?.isEnabled = !self.annotationView.hasAnnotations
        }
        panel.contentView = content
        configureOverlayPanel(panel, levelOffset: 1)
        panel.hasShadow = false
        panel.onCancel = { [weak self] in self?.cancel() }
        panel.orderFrontRegardless()
        canvasWindow = panel
    }

    private func presentToolbar() {
        let toolbarSize = NSSize(width: 900, height: 72)
        let panel = ScreenshotOverlayPanel(
            contentRect: NSRect(origin: toolbarOrigin(for: toolbarSize), size: toolbarSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
            screen: selection.screen
        )
        panel.setFrameOrigin(toolbarOrigin(for: toolbarSize))
        configureOverlayPanel(panel, levelOffset: 2)
        panel.hasShadow = true
        panel.contentView = makeToolbarView(size: toolbarSize)
        panel.onCancel = { [weak self] in self?.cancel() }
        panel.orderFrontRegardless()
        panel.makeKey()
        toolbarWindow = panel
        showMoveHint()
    }

    private func showMoveHint() {
        if handles.moveMode {
            show(localized("拖动内部移动选区，拖动边框或四角调整大小",
                           "Drag inside to move. Drag an edge or corner to resize."))
        } else {
            message.removeFromSuperview()
        }
    }

    private func makeToolbarView(size: NSSize) -> NSView {
        let material = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 12
        material.layer?.masksToBounds = true

        let tools = NSSegmentedControl(
            labels: Array(repeating: "", count: 10),
            trackingMode: .selectOne,
            target: self,
            action: #selector(toolChanged(_:))
        )
        tools.selectedSegment = 0
        tools.setImage(symbol("arrow.up.and.down.and.arrow.left.and.right", description: localized("移动选区", "Move selection")), forSegment: 0)
        tools.setImage(symbol("pencil.tip", description: localized("画笔", "Pen")), forSegment: 1)
        tools.setImage(symbol("line.diagonal", description: localized("直线", "Line")), forSegment: 2)
        tools.setImage(symbol("rectangle", description: localized("矩形", "Rectangle")), forSegment: 3)
        tools.setImage(symbol("circle", description: localized("圆形或椭圆", "Circle or ellipse")), forSegment: 4)
        tools.setImage(symbol("arrow.up.right", description: localized("箭头", "Arrow")), forSegment: 5)
        tools.setImage(symbol("highlighter", description: localized("高亮", "Highlight")), forSegment: 6)
        tools.setImage(symbol("square.grid.3x3", description: localized("马赛克", "Mosaic")), forSegment: 7)
        tools.setImage(symbol("textformat", description: localized("文字", "Text")), forSegment: 8)
        tools.setImage(symbol("1.circle", description: localized("序号", "Number")), forSegment: 9)
        let toolTips = [
            localized("移动选区 (V)，标注时可按住 Option 拖动", "Move selection (V), or Option-drag while drawing"),
            localized("画笔 (P / 1)", "Pen (P / 1)"),
            localized("直线 (L / 2)", "Line (L / 2)"),
            localized("矩形 (R / 3)", "Rectangle (R / 3)"),
            localized("椭圆 (O / 4)", "Ellipse (O / 4)"),
            localized("箭头 (A / 5)", "Arrow (A / 5)"),
            localized("高亮 (H / 6)", "Highlight (H / 6)"),
            localized("马赛克 (M / 7)", "Mosaic (M / 7)"),
            localized("文字 (T / 8)", "Text (T / 8)"),
            localized("序号 (N / 9)", "Number (N / 9)"),
        ]
        for index in toolTips.indices {
            tools.setWidth(32, forSegment: index)
            tools.setToolTip(toolTips[index], forSegment: index)
        }
        toolControl = tools

        let colorWell = NSColorWell()
        self.well = colorWell
        colorWell.color = .systemRed
        colorWell.colorWellStyle = .minimal
        colorWell.target = self
        colorWell.action = #selector(colorChanged(_:))
        colorWell.toolTip = localized("标注颜色", "Annotation color")

        let lineWidth = NSSlider(
            value: 1,
            minValue: 0.5,
            maxValue: 3,
            target: self,
            action: #selector(lineWidthChanged(_:))
        )
        lineWidth.frame.size.width = 74
        lineWidth.toolTip = localized("线条粗细", "Line width")

        let longCapture = iconButton(
            "arrow.down.to.line",
            help: localized("长截图", "Long screenshot"),
            action: #selector(longCapturePressed)
        )
        longCaptureButton = longCapture

        let undo = iconButton(
            "arrow.uturn.backward",
            help: localized("撤销", "Undo"),
            action: #selector(undoAnnotation)
        )
        undo.isEnabled = false
        undoButton = undo

        let redo = iconButton(
            "arrow.uturn.forward",
            help: localized("重做", "Redo"),
            action: #selector(redoAnnotation)
        )
        redo.isEnabled = false
        redoButton = redo

        let clear = iconButton(
            "trash",
            help: localized("清空标注", "Clear annotations"),
            action: #selector(clearAnnotations)
        )
        clear.isEnabled = false
        clearButton = clear

        let cancel = iconButton(
            "xmark",
            help: localized("取消", "Cancel"),
            action: #selector(cancelPressed)
        )
        cancel.keyEquivalent = "\u{1b}"

        let done = iconButton(
            "checkmark",
            help: localized("完成、保存并复制", "Finish, save and copy"),
            action: #selector(donePressed)
        )
        done.contentTintColor = .systemGreen
        done.keyEquivalent = "\r"

        let sendToTranslation = iconButton(
            "translate",
            help: localized("发送到快速翻译", "Send to Quick Translate"),
            action: #selector(sendToTranslationPressed)
        )
        sendToTranslation.contentTintColor = .systemPurple

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [
            tools,
            colorWell,
            lineWidth,
            longCapture,
            undo,
            redo,
            clear,
            iconButton("ellipsis.circle", help: localized("更多工具", "More tools"), action: #selector(more(_:))),
            divider,
            cancel,
            sendToTranslation,
            done,
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: material.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: material.centerYAnchor, constant: 8),
            divider.heightAnchor.constraint(equalToConstant: 24),
            lineWidth.widthAnchor.constraint(equalToConstant: 74),
        ])
        return material
    }

    private weak var well: NSColorWell?
    private var recognition: Task<Void, Never>?
    private let message = NSTextField(labelWithString: "")

    private func show(_ text: String) {
        guard let view = toolbarWindow?.contentView else { return }
        message.stringValue = "  \(text)  "
        message.drawsBackground = true
        message.backgroundColor = .windowBackgroundColor
        message.sizeToFit()
        message.setFrameOrigin(.init(x: view.frame.midX - message.frame.width / 2, y: 0))
        if message.superview == nil { view.addSubview(message) }
    }

    @objc private func more(_ sender: NSButton) {
        guard recognition == nil else { return }
        let menu = NSMenu()
        for (title, action) in [
            (localized("贴图悬浮", "Pin image"), #selector(pin)),
            (localized("取色并复制色值", "Pick and copy color"), #selector(pick)),
            (localized("识别并复制文字", "Copy recognized text"), #selector(ocr)),
            (localized("自动打码预览", "Preview automatic redaction"), #selector(mask))
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        annotationView.pickPoint = nil
        message.removeFromSuperview()
        menu.popUp(positioning: nil, at: .zero, in: sender)
    }

    @objc private func pin() {
        guard let image = annotationView.renderedImage() else { return }
        ScreenshotPin.show(image, at: currentRect)
        cancel()
    }

    @objc private func pick() {
        show(localized("在选区内点击取色", "Click inside the image to pick a color"))
        annotationView.pickPoint = { [weak self] point in
            guard let self, let image = annotationView.renderedImage(),
                  let pixel = image.cropping(to: CGRect(x: floor(point.x), y: CGFloat(image.height - 1) - floor(point.y),
                                                        width: 1, height: 1)),
                  let color = NSBitmapImageRep(cgImage: pixel).colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB) else { return }
            well?.color = color
            annotationView.annotationColor = color
            let hex = "#" + [color.redComponent, color.greenComponent, color.blueComponent]
                .map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
            copy(hex, success: localized("已复制 ", "Copied ") + hex)
        }
    }

    private func copy(_ text: String, success: String) {
        let board = NSPasteboard.general
        board.clearContents()
        show(board.setString(text, forType: .string) ? success : localized("复制失败", "Copy failed"))
    }

    @objc private func ocr() { recognize(mask: false) }
    @objc private func mask() { recognize(mask: true) }

    private func recognize(mask: Bool) {
        guard let image = annotationView.renderedImage() else { return }
        show(localized("正在本机识别…", "Recognizing locally…"))
        recognition = Task { [weak self] in
            defer { self?.recognition = nil }
            do {
                let result = try await AppCancellableDetachedWork.run { try ScreenshotRecognition.read(image) }
                guard let self, !Task.isCancelled, !hasFinished else { return }
                if mask {
                    annotationView.redact(result.masks)
                    show(localized("已遮盖 \(result.masks.count) 处，可能有遗漏，请检查后保存，可撤销",
                                   "\(result.masks.count) masked. Check for omissions before saving. Undo available."))
                } else if result.text.isEmpty {
                    show(localized("未识别到文字", "No text found"))
                } else {
                    copy(result.text, success: localized("已复制识别文字", "Text copied"))
                }
            } catch {
                self?.show(error.localizedDescription)
            }
        }
    }

    private func installKeyMonitor() {
        let escapeHotKeyMonitor = ScreenshotEscapeHotKeyMonitor { [weak self] in
            self?.cancel()
        }
        escapeHotKeyMonitor.start()
        self.escapeHotKeyMonitor = escapeHotKeyMonitor

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.annotationView.isEditingText {
                return event
            }
            if event.keyCode == 53 {
                self.cancel()
                return nil
            }
            if self.handles.isDragging { return nil }
            if event.keyCode == 36 || event.keyCode == 76 {
                self.complete()
                return nil
            }
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "z" {
                if event.modifierFlags.contains(.shift) {
                    self.annotationView.redo()
                } else {
                    self.annotationView.undo()
                }
                return nil
            }
            let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
            if event.modifierFlags.intersection(blockedModifiers).isEmpty,
               event.charactersIgnoringModifiers?.lowercased() == "v" {
                self.selectTool(nil)
                return nil
            }
            if event.modifierFlags.intersection(blockedModifiers).isEmpty,
               let value = event.charactersIgnoringModifiers,
               let tool = ScreenshotAnnotationTool.shortcut(value) {
                self.selectTool(tool)
                return nil
            }
            return event
        }
    }

    private func configureOverlayPanel(_ panel: NSPanel, levelOffset: Int) {
        configureScreenshotOverlayPanel(panel, levelOffset: levelOffset)
    }

    private func toolbarOrigin(for size: NSSize) -> NSPoint {
        let visible = selection.screen.visibleFrame
        let horizontal = min(
            max(currentRect.midX - size.width / 2, visible.minX + 8),
            visible.maxX - size.width - 8
        )
        let below = currentRect.minY - size.height - 10
        if below >= visible.minY + 8 {
            return NSPoint(x: horizontal, y: below)
        }
        let above = currentRect.maxY + 10
        return NSPoint(
            x: horizontal,
            y: min(above, visible.maxY - size.height - 8)
        )
    }

    @objc private func toolChanged(_ sender: NSSegmentedControl) {
        selectTool(ScreenshotAnnotationTool(rawValue: sender.selectedSegment - 1))
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        annotationView.annotationColor = sender.color
    }

    @objc private func lineWidthChanged(_ sender: NSSlider) {
        annotationView.lineWidthScale = CGFloat(sender.doubleValue)
    }

    @objc private func undoAnnotation() {
        annotationView.undo()
    }

    @objc private func redoAnnotation() {
        annotationView.redo()
    }

    @objc private func clearAnnotations() {
        annotationView.clear()
    }

    @objc private func cancelPressed() {
        cancel()
    }

    @objc private func donePressed() {
        complete()
    }

    @objc private func sendToTranslationPressed() {
        completeToTranslation()
    }

    @objc private func longCapturePressed() {
        guard recognition == nil, !hasFinished, !annotationView.hasAnnotations,
              let adjusted = selection.adjusted(to: annotationView.selectionRect) else { return }
        hasFinished = true
        dismissWindows()
        onRequestLongCapture?(adjusted)
        onComplete = nil
        onSendToTranslation = nil
        onCancel = nil
        onRequestLongCapture = nil
    }

    private func complete() {
        guard recognition == nil, !hasFinished, let image = annotationView.renderedImage() else { return }
        hasFinished = true
        dismissWindows()
        onComplete?(image)
        onComplete = nil
        onSendToTranslation = nil
        onCancel = nil
        onRequestLongCapture = nil
    }

    private func completeToTranslation() {
        guard recognition == nil, !hasFinished, let image = annotationView.renderedImage() else { return }
        hasFinished = true
        dismissWindows()
        onSendToTranslation?(image)
        onComplete = nil
        onSendToTranslation = nil
        onCancel = nil
        onRequestLongCapture = nil
    }

    private func finish(cancelled: Bool) {
        guard !hasFinished else { return }
        hasFinished = true
        dismissWindows()
        if cancelled {
            onCancel?()
        }
        onComplete = nil
        onSendToTranslation = nil
        onCancel = nil
        onRequestLongCapture = nil
    }

    private func dismissWindows() {
        recognition?.cancel()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        escapeHotKeyMonitor?.stop()
        escapeHotKeyMonitor = nil
        toolbarWindow?.orderOut(nil)
        canvasWindow?.orderOut(nil)
        backdropWindows.forEach { $0.orderOut(nil) }
        toolbarWindow = nil
        canvasWindow = nil
        backdropWindows.removeAll()
    }

    private func selectTool(_ tool: ScreenshotAnnotationTool?) {
        annotationView.commitActiveTextEditing()
        annotationView.pickPoint = nil
        handles.moveMode = tool == nil
        if let tool { annotationView.tool = tool }
        toolControl?.selectedSegment = tool.map { $0.rawValue + 1 } ?? 0
        annotationView.window?.invalidateCursorRects(for: annotationView)
        showMoveHint()
    }

    private func iconButton(_ symbolName: String, help: String, action: Selector) -> NSButton {
        let button = NSButton(title: "", target: self, action: action)
        button.image = symbol(symbolName, description: help)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.bezelStyle = .circular
        button.toolTip = help
        return button
    }

    private func symbol(_ name: String, description: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: description)
            ?? NSImage(size: NSSize(width: 16, height: 16))
    }

    private func localized(_ chinese: String, _ english: String) -> String {
        isEnglish ? english : chinese
    }
}

private final class ScreenshotOverlayPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

private final class ScreenshotBackdropView: NSView {
    var onCancel: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.38).setFill()
        bounds.fill()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        onCancel?()
    }
}
