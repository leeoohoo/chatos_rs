import AppKit
import SwiftUI

struct ChatOSApp: App {
    @NSApplicationDelegateAdaptor(ChatOSApplicationDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            ChatOSSettingsSceneView(model: appDelegate.model)
                .background(CompactWindowChromeConfigurator())
                .frame(minWidth: 1_180, minHeight: 760)
        }
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            ChatOSGlobalUtilityCommands(model: appDelegate.model)
        }
    }
}

@main
private enum ChatOSProcessEntryPoint {
    @MainActor
    static func main() {
        if GlobalUtilitiesCompanionApplication.shouldRun {
            GlobalUtilitiesCompanionApplication.run()
        } else {
            // A clean install must never send the first provider key to the legacy service.
            // Existing profiles keep their history until the owner explicitly switches.
            let legacyStore = RuntimeConfiguration.nativeConnectorStateURL.deletingLastPathComponent()
                .appendingPathComponent("LocalAgent/local-agent.sqlite3")
            UserDefaults.standard.register(defaults: [
                "ChatOSDeviceMemory": !FileManager.default.fileExists(atPath: legacyStore.path)
            ])
            ChatOSApp.main()
        }
    }
}

struct ChatOSMainSceneView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        RootView()
            .environmentObject(model)
            .environment(model.resources)
            .environment(\.locale, model.interfaceLocale)
            .environment(\.interfaceFontScale, model.localPreferences.interfaceFontScale)
            .dynamicTypeSize(model.localPreferences.interfaceDynamicTypeSize)
            .frame(minWidth: 1_100, minHeight: 720)
            .background(CompactWindowChromeConfigurator())
    }
}

struct ChatOSSettingsSceneView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        SettingsView()
            .environmentObject(model)
            .environment(model.resources)
            .environment(\.locale, model.interfaceLocale)
            .environment(\.interfaceFontScale, model.localPreferences.interfaceFontScale)
            .dynamicTypeSize(model.localPreferences.interfaceDynamicTypeSize)
    }
}

/// SwiftUI can recreate a scene's toolbar after the Scene-level style has been
/// applied. Reassert the AppKit window chrome from inside the hosted hierarchy so
/// navigation titles never turn the title and toolbar back into two separate rows.
private struct CompactWindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        configureWhenAttached(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configureWhenAttached(nsView)
    }

    private func configureWhenAttached(_ view: NSView) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.toolbarStyle = .unifiedCompact
            window.titleVisibility = .hidden
        }
    }
}

private struct ChatOSGlobalUtilityCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(after: .windowList) {
            Button(model.localized("显示主窗口", english: "Show Main Window")) {
                model.showMainWindow()
            }
            .keyboardShortcut("0", modifiers: .command)
        }
        CommandMenu(model.localized("全局工具", english: "Global Utilities")) {
            Button(model.localized("区域截图", english: "Region Screenshot")) {
                model.globalUtilityCoordinator.trigger(.screenshot)
            }
            Divider()
            Button(model.localized("剪贴板历史", english: "Clipboard History")) {
                model.globalUtilityCoordinator.trigger(.clipboardHistory)
            }
            Button(model.localized("快速搜索", english: "Quick Search")) {
                model.globalUtilityCoordinator.trigger(.quickSearch)
            }
        }
    }
}
