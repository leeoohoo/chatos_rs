@preconcurrency import ApplicationServices

extension ComputerController {
    func permissions(onboardingPresented: Bool = false) -> PermissionDTO {
        PermissionSupport.diagnostics(
            onboardingPresented: onboardingPresented
        )
    }

    func requestPermissions(
        screenRecording: Bool,
        accessibility: Bool
    ) async -> PermissionDTO {
        var requested = Set<MacPermissionKind>()
        if screenRecording { requested.insert(.screenRecording) }
        if accessibility { requested.insert(.accessibility) }
        guard !requested.isEmpty else {
            return permissions()
        }
        await PermissionOnboarding.present(requestedPermissions: requested)
        return permissions(onboardingPresented: true)
    }

    func requireAccessibility() throws {
        guard AXIsProcessTrusted() else {
            throw VisualComputerUseError.accessibilityPermissionRequired
        }
    }
}
