import SwiftUI

struct AuthenticationGateView<Content: View>: View {
    @ObservedObject var authentication: AuthenticationViewModel
    @State private var showRestoreHint = false
    @ViewBuilder var content: () -> Content

    var body: some View {
        switch authentication.phase {
        case .restoring:
            VStack(spacing: 14) {
                Image(systemName: "sparkles")
                    .appFont(.system(size: 36))
                    .foregroundStyle(AppPalette.ai)
                ProgressView("正在恢复登录状态…")
                    .controlSize(.small)
                if showRestoreHint {
                    Text("如果 macOS 弹出钥匙串访问请求，请核对应用名称，在系统弹窗中处理。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
            }
            .task {
                showRestoreHint = false
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                showRestoreHint = true
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .signedOut, .authenticating:
            LoginView(authentication: authentication)
        case .authenticated:
            content()
        }
    }
}
