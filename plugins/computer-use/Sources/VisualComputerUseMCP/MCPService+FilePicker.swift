import Foundation
import MCP

extension MCPService {
    /// Bounded local selection works without a template or managed host.
    /// Opening or uploading remains a separate user-authorized operation.
    func selectFile(_ args: WorkflowArgs) async throws -> CallTool.Result {
        guard Set(args.keys) == ["path", "observation_id"] else { throw WorkflowError.invalid }
        let file = try FilePickerEvidence(args.line("path"))
        let before = try await workflowTarget(args)
        guard let app = before.bundle, !app.isEmpty, let panel = before.frame, let region = observedRegion,
              ComputerController.contains(region, panel) else {
            throw WorkflowError("No input sent. Observe the entire focused macOS Open panel.")
        }
        var runner = WorkflowRunner(io: workflowIO, initial: before, bundle: app)
        observationID = nil
        needsObservation = true
        do {
            let picker = try await runner.start()
            let selected = try await runner.selectFile(file, in: picker)
            return try await workflowResult(selected, "file selected in picker; verify before Open", runner, reportProgress: false)
        } catch {
            let status = runner.posted > 0 ? "Input may have been sent. Do not repeat." : "No input sent."
            throw WorkflowError("File selection stopped after \(runner.posted) attempted actions. \(status) Observe the current panel. \(error.localizedDescription)")
        }
    }
}
