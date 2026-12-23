import CryptoKit
import Foundation
import MCP
import Testing
@testable import VisualComputerUseMCP

private func sandbox() throws -> URL {
    let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    return dir
}

private func template(_ names: [String] = ["Plugins", "Versions"]) -> WorkflowTemplate {
    var nav = WorkflowStep(.navigate)
    nav.labels = names
    return .init(id: "versions", kind: .visual, bundle: "com.example.Test",
                 scope: workflowDigest(["Admin"]), steps: [nav])
}

@Test func workflowPersistsRevisionsAndIsolatesStorage() throws {
    let dir = try sandbox()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WorkflowStore(root: dir.path)
    let other = WorkflowStore(root: dir.appendingPathComponent("other").path)
    try store.transaction { try $0.install(template(), replacing: nil) }
    #expect(try other.read().items.isEmpty)
    let again = WorkflowStore(root: dir.path)
    #expect(try again.read().items["versions"]?.current.steps.first?.labels == ["Plugins", "Versions"])
    #expect(throws: WorkflowError.self) { try again.transaction { try $0.install(template(), replacing: nil) } }
    try again.transaction { try $0.install(template(["Details"]), replacing: 1) }
    try store.transaction { try $0.manage("versions", action: "rollback", revision: 1) }
    #expect(try again.read().items["versions"]?.current.revision == 1)
    try store.transaction { try $0.manage("versions", action: "disable", revision: nil) }
    #expect(try again.read().items["versions"]?.enabled == false)
    #expect(throws: WorkflowError.self) { try store.transaction { try $0.install(template(["Publish"]), replacing: 1) } }
    try store.transaction { try $0.manage("versions", action: "delete", revision: nil) }
    #expect(try again.read().items.isEmpty)
    let file = dir.appendingPathComponent("workflows/v1/library.json")
    let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    try Data("bad".utf8).write(to: file)
    #expect(throws: WorkflowError.self) { try again.read() }
    #expect(throws: WorkflowError.self) { try store.transaction { $0.items.removeAll() } }
}

@Test func workflowRejectsRedirectedStorageAndPrivateFallback() throws {
    let dir = try sandbox()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("workflows"), withDestinationURL: dir)
    let redirected = WorkflowStore(root: dir.path)
    #expect(throws: WorkflowError.self) { try redirected.read() }
    let a = WorkflowStore(root: nil)
    try a.transaction { try $0.install(template(), replacing: nil) }
    #expect(!a.persistent)
    #expect(try WorkflowStore(root: nil).read().items.isEmpty)
}

@Test func workflowCrashJournalIsCrossWorkerAndChannelIndependent() throws {
    let dir = try sandbox()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = WorkflowStore(root: dir.path)
    let build = try WorkflowBuild(sampleBuild())
    let alternate = try WorkflowBuild(sampleBuild(channel: "beta"))
    let view = workflowView([])
    func make(_ b: WorkflowBuild, _ action: String) -> WorkflowSession.Checkpoint {
        .init(id: "update", revision: nil, build: b, goal: .publish, action: action,
              desktop: view.desktop, digest: view.digest, steps: [])
    }
    let worker = WorkflowStore(root: dir.path)
    try store.transaction { try $0.claim(make(build, "workflow_upload")) }
    #expect(throws: WorkflowError.self) { try worker.transaction { try $0.claim(make(alternate, "workflow_upload")) } }
    #expect(throws: WorkflowError.self) { try worker.transaction { try $0.resolve(alternate, published: false) } }
    try worker.transaction { try $0.resolve(build, published: false) }
    try store.transaction { try $0.claim(make(build, "workflow_commit")) }
    let afterRestart = WorkflowStore(root: dir.path)
    #expect(throws: WorkflowError.self) { try afterRestart.transaction { try $0.claim(make(build, "workflow_commit")) } }
    #expect(throws: WorkflowError.self) { try afterRestart.transaction { try $0.resolve(build, published: false) } }
    try afterRestart.transaction { try $0.resolve(build, published: true) }
    #expect(throws: WorkflowError.self) { try store.transaction { try $0.claim(make(alternate, "workflow_commit")) } }
    let file = dir.appendingPathComponent("workflows/v1/library.json")
    let data = try String(contentsOf: file, encoding: .utf8)
    for secret in [build.account, build.plugin, build.version, build.publisher, build.sha256, build.file] {
        #expect(!data.contains(secret))
    }
}

@Test func workflowTicketsBindWindowInputFileGoalAndExpiry() throws {
    let build = try WorkflowBuild(sampleBuild())
    let view = workflowView([])
    let token = WorkflowSession.Checkpoint(id: "update", revision: nil, build: build, goal: .preview,
                                           action: "workflow_upload", desktop: view.desktop, digest: view.digest, steps: [])
    var args: WorkflowArgs = ["ticket": .string(token.token), "id": "update", "build": .object(sampleBuild())]
    try token.matches(args, name: "workflow_upload", current: view)
    #expect(throws: WorkflowError.self) { try token.matches(args, name: "workflow_commit", current: view) }
    #expect(throws: WorkflowError.self) { try token.matches(args, name: "workflow_upload", current: workflowView([], keys: 1)) }
    #expect(throws: WorkflowError.self) { try token.matches(args, name: "workflow_upload", current: workflowView([], digest: 9)) }
    #expect(throws: WorkflowError.self) {
        try token.matches(args, name: "workflow_upload", current: view, now: token.issued + .seconds(90))
    }
    args["build"] = .object(sampleBuild("0.9.4"))
    #expect(throws: WorkflowError.self) { try token.matches(args, name: "workflow_upload", current: view) }
    var session = WorkflowSession()
    session.ticket = token
    session.willCall("observe_screen")
    #expect(session.ticket == nil)
}

@Test func workflowBindsVerifiedVisualSegmentsWithoutSavingInput() throws {
    let start = workflowView([]).desktop
    let end = workflowView([], clicks: 2).desktop
    let seed = template()
    var draft = WorkflowDraft(id: seed.id, kind: seed.kind, replacing: nil, template: .init(
        id: seed.id, kind: seed.kind, bundle: seed.bundle, scope: seed.scope, steps: []), target: start)
    let visual = try VisualSteps(["navigation_labels": ["Plugins", "Versions"], "observation_id": "stale",
                                  "expect_text": "Private data A", "stop_on_text": "Old error"])
    draft.record(visual, report: .init(reason: .verified, actionsPosted: 2, elapsedMS: 198), bundle: seed.bundle,
                 before: start, after: end, scope: seed.scope)
    let learned = try #require(draft.template)
    try learned.validate()
    let node = try #require(learned.steps.first)
    let bound = try node.bind(["expect_text": "Private data B", "stop_on_text": "New error"], observation: "fresh")
    #expect(bound["navigation_labels"] == ["Plugins", "Versions"])
    #expect(bound["observation_id"] == "fresh")
    #expect(bound["expect_text"] == "Private data B")
    #expect(throws: WorkflowError.self) { try node.bind(["expect_text": "Invalid"], observation: "fresh") }
    let saved = String(decoding: try JSONEncoder().encode(learned), as: UTF8.self)
    for value in ["Private data", "Old error", "stale"] { #expect(!saved.contains(value)) }
    draft.record(visual, report: .init(reason: .timeout, actionsPosted: 1, elapsedMS: 3500), bundle: seed.bundle,
                 before: end, after: end, scope: seed.scope)
    #expect(draft.interrupted)
}

@Test func workflowRejectsChangedArtifactOrUnboundData() throws {
    let dir = try sandbox()
    defer { try? FileManager.default.removeItem(at: dir) }
    var args = sampleBuild()
    let file = dir.appendingPathComponent("fixture-0.9.3.tgz")
    let payload = Data("test fixture".utf8)
    try payload.write(to: file)
    args["sha256"] = .string(SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined())
    args["path"] = .string(file.path)
    let b = try WorkflowBuild(args)
    try b.checkArtifact()
    try Data("replaced".utf8).write(to: file)
    #expect(throws: WorkflowError.self) { try b.checkArtifact() }
    let invalid: [WorkflowArgs] = [["path": "/private/tmp/../fixture-0.9.3.tgz"], ["version": "0.9.4"],
                                   ["channel": "automatic"], ["sha256": "a123"], ["permissions": ["x", "x"]],
                                   ["publisher": "wrong\ninput"], ["keys": ["return"]], ["confirmed": true]]
    for change in invalid {
        #expect(throws: WorkflowError.self) { try WorkflowBuild(args.merging(change) { _, v in v }) }
    }
}

@Test func workflowMCPNoSuccessFromModelClaims() async throws {
    let service = MCPService()
    let start = await service.call(name: "workflow_learn", arguments: ["id": "fixture", "action": "start", "kind": "obsidian"])
    #expect(start.isError == false)
    for args: WorkflowArgs in [["id": "fixture", "action": "finish", "success": true], ["id": "fixture", "action": "finish"]] {
        let invalid = await service.call(name: "workflow_learn", arguments: args)
        #expect(invalid.isError == true)
    }
    let discard = await service.call(name: "workflow_learn", arguments: ["id": "fixture", "action": "discard"])
    #expect(discard.isError == false)
    let stale = await service.call(name: "workflow_run", arguments: ["id": "fixture", "observation_id": "stale"])
    #expect(stale.isError == true)
    for t in WorkflowTools.tools where WorkflowTools.external.contains(t.name) {
        #expect(t._meta?["chatos/approvalMode"] == "per_call")
        #expect(t._meta?["chatos/riskLevel"] == "high")
        #expect(t.annotations.destructiveHint == true)
    }
}

@Test func workflowGrantIsScopedAndExpiresOnArtifactReplacement() throws {
    let dir = try sandbox()
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("fixture-0.9.3.tgz")
    try Data("abc".utf8).write(to: file)
    let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let now = Date()
    let grant: [String: Any] = ["path": file.path, "size": 3, "sha256": digest,
                               "expires_at_unix_ms": Int64(now.timeIntervalSince1970 * 1000) + 30000]
    try JSONSerialization.data(withJSONObject: grant).write(to: dir.appendingPathComponent("fg_one.json"))
    let valid = try WorkflowFileGrant(id: "fg_one", expected: digest, root: dir.path)
    try valid.revalidate(expected: digest)
    #expect(throws: WorkflowError.self) { try WorkflowFileGrant(id: "../fg_one", expected: digest, root: dir.path) }
    #expect(throws: WorkflowError.self) { try WorkflowFileGrant(id: "fg_one", expected: "bad", root: dir.path) }
    #expect(throws: WorkflowError.self) {
        try WorkflowFileGrant(id: "fg_one", expected: digest, root: dir.path, now: now.addingTimeInterval(31))
    }
    try Data("xyz".utf8).write(to: file, options: .atomic)
    #expect(throws: WorkflowError.self) { try valid.revalidate(expected: digest) }
}

@Test func workflowMCPSavesRestartsAndSelectsANewPackage() async throws {
    let dir = try sandbox()
    defer { try? FileManager.default.removeItem(at: dir) }
    for index in 1...2 {
        let filename = "fixture-1.1.\(index).tgz"
        let artifact = dir.appendingPathComponent(filename)
        let bytes = Data("build \(index)".utf8)
        try bytes.write(to: artifact)
        var values = sampleBuild("1.1.\(index)")
        values["sha256"] = .string(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        values["path"] = .string(artifact.path)
        let build = try WorkflowBuild(values)
        let screens = releaseScreens(build, swapped: index == 2)
        let fake = FixtureDesktop(screens)
        let service = MCPService(workflowIO: fake, workflowDataRoot: dir.path)
        let initial = try await fake.workflowResult(screens[0])
        await service.record(initial)
        if index == 1 {
            let started = await service.call(name: "workflow_learn", arguments: [
                "id": "release-fixture", "action": "start", "kind": "release"])
            #expect(started.isError == false)
        } else {
            let list = await service.call(name: "workflow_find", arguments: ["kind": "release"])
            let templates = try #require(list.structuredContent?.objectValue?["templates"]?.arrayValue)
            #expect(templates.first?.objectValue?["id"] == "release-fixture")
        }
        var args: WorkflowArgs = ["id": "release-fixture", "observation_id": .string(initial.metadata.observationID),
                                  "build": .object(values), "goal": "select", "inspect_only": true]
        let inspect = await service.call(name: "workflow_run", arguments: args)
        #expect(inspect.isError == false)
        #expect(await fake.posted.isEmpty)
        args["observation_id"] = try #require(inspect.structuredContent?.objectValue?["observationID"])
        args["inspect_only"] = false
        let result = await service.call(name: "workflow_run", arguments: args)
        #expect(result.isError == false)
        #expect(result.structuredContent?.objectValue?["workflow"]?.stringValue?.contains("no upload") == true)
        #expect(await fake.posted.count == 6)
        if index == 1 {
            let saved = await service.call(name: "workflow_learn", arguments: ["action": "finish", "id": "release-fixture"])
            #expect(saved.structuredContent?.objectValue?["persistent"] == true)
        } else {
            args["goal"] = "publish"
            args["observation_id"] = try #require(result.structuredContent?.objectValue?["observationID"])
            let refused = await service.call(name: "workflow_run", arguments: args)
            #expect(refused.isError == true)
            #expect(await fake.posted.count == 6)
        }
    }
}
