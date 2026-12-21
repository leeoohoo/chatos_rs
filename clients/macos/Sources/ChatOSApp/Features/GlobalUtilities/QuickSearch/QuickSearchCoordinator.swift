import AppKit
import ChatOSCore
import SwiftUI
import QuickLookUI

@MainActor
final class QuickSearchCoordinator {
    var onBuiltInAction: ((QuickSearchBuiltInAction) -> Void)?
    var shortcutLabelProvider: (() -> String)?

    private var previewPanel: NSPanel?
    private weak var context: (any GlobalUtilityContext)?
    private let viewModel: QuickSearchViewModel
    private let panelController: GlobalCommandPanelController

    init(context: any GlobalUtilityContext) {
        self.context = context
        self.viewModel = QuickSearchViewModel(context: context)
        self.panelController = GlobalCommandPanelController(size: NSSize(width: 760, height: 520))
        panelController.onPanelDismiss = { [weak viewModel] in viewModel?.endPresentation() }
        viewModel.onPreview = { [weak self] url in self?.preview(url) }
        viewModel.onExecute = { [weak self] action in
            self?.execute(action)
        }
        viewModel.onCancel = { [weak self] in
            self?.panelController.closeAndRestorePreviousApplication()
        }
    }

    func toggle() {
        if panelController.isPresented {
            viewModel.endPresentation()
            panelController.closeAndRestorePreviousApplication()
            return
        }
        viewModel.prepareForPresentation()
        panelController.setRootView(QuickSearchView(
            viewModel: viewModel,
            isEnglish: context?.globalUtilityIsEnglish == true,
            shortcutLabel: shortcutLabelProvider?() ?? "⌘ Space"
        ))
        panelController.present(focusingFirstTextInput: true)
    }

    @discardableResult
    func dismissIfPresented() -> Bool {
        guard panelController.isPresented else { return false }
        viewModel.endPresentation()
        panelController.closeAndRestorePreviousApplication()
        return true
    }

    private func preview(_ url: URL?) {
        if let panel = previewPanel {
            panelController.window?.removeChildWindow(panel)
            (panel.contentView as? QLPreviewView)?.close()
            panel.orderOut(nil)
            previewPanel = nil
            return
        }
        guard let url, let window = panelController.window else { return }
        let rect = NSRect(x: window.frame.midX - 310, y: window.frame.midY - 190, width: 620, height: 380)
        let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        guard let view = QLPreviewView(frame: NSRect(origin: .zero, size: rect.size), style: .normal) else { return }
        panel.level = window.level
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.contentView = view
        view.previewItem = url as NSURL
        window.addChildWindow(panel, ordered: .above)
        previewPanel = panel
    }

    private func execute(_ action: QuickSearchAction) {
        viewModel.endPresentation()
        switch action {
        case let .copyCalculation(value):
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            panelController.closeAndRestorePreviousApplication()
        case .openConversation, .openAgent, .openRoom:
            panelController.closeWithoutRestoringPreviousApplication()
            context?.openSearchDestination(action)
        case let .openProject(projectID):
            panelController.closeWithoutRestoringPreviousApplication()
            context?.globalUtilityOpenProject(projectID)
        case let .openContact(contactID):
            panelController.closeWithoutRestoringPreviousApplication()
            context?.globalUtilityOpenContact(contactID)
        case let .openApplication(url):
            panelController.closeWithoutRestoringPreviousApplication()
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        case let .openFile(url):
            panelController.closeWithoutRestoringPreviousApplication()
            NSWorkspace.shared.open(url)
        case let .revealFile(url):
            panelController.closeWithoutRestoringPreviousApplication()
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case let .builtIn(action):
            switch action {
            case .screenshot, .screenRecording, .clipboardHistory:
                panelController.closeAndRestorePreviousApplication { [weak self] in
                    self?.onBuiltInAction?(action)
                }
            case .openSettings, .openRuntimePermissions:
                panelController.closeWithoutRestoringPreviousApplication()
                onBuiltInAction?(action)
            }
        }
    }
}
