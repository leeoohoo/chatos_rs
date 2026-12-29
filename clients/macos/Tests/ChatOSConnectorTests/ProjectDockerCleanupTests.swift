import Foundation
import Testing
@testable import ChatOSConnector

struct ProjectDockerCleanupTests {
    typealias Object = ProjectDockerAPI.Object
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().resolvingSymlinksInPath()
    let id = String(repeating: "a", count: 64)
    let network = String(repeating: "b", count: 64)
    let model = Data(#"{"name":"demo","services":{"probe":{"image":"sample"}},"networks":{"default":{}}}"#.utf8)

    func compose(run: String = "current", writable: Bool = true) -> ProjectCompose {
        .init(root: root.path, peers: [], cli: "", engine: "", writable: writable,
              cleanup: .init(runID: run))
    }

    func labels(_ owner: String? = nil) -> [String: String] {
        let path = owner ?? root.path
        return ["com.docker.compose.project": "demo", "com.docker.compose.service": "probe",
                "com.docker.compose.project.config_files": "-", "com.docker.compose.project.working_dir": path,
                "com.chatos.project-root": ProjectCompose.rootKey(path),
                "com.chatos.compose-owner": ProjectCompose.managedName(root: path, name: "demo")]
    }

    func engine(_ labels: [String: String], running: Bool = false, volume: Bool = false,
                readOnly: Bool = true, extra: [Object] = [], writable: Bool = true,
                autoRemove: Bool = false) throws -> ProjectDockerAPI {
        let row: Object = ["Id": id, "Names": ["/demo-probe-1"], "Labels": labels,
                           "NetworkSettings": ["Networks": Object()]]
        let info: Object = ["Id": id, "Config": ["Labels": labels], "State": ["Running": running],
                            "HostConfig": ["Privileged": false, "ReadonlyRootfs": readOnly, "AutoRemove": autoRemove],
                            "Mounts": volume ? [["Type": "volume", "Name": "data", "RW": true]] : []]
        let bridge: Object = ["Id": network, "Name": "demo_default", "Driver": "bridge", "Scope": "local",
                              "Internal": false, "Containers": [:] as Object,
                              "Labels": ["com.docker.compose.project":"demo","com.docker.compose.network":"default",
                                         "com.chatos.project-root": ProjectCompose.rootKey(root.path)]]
        let responses: [String: Data] = try [
            "/containers/json?all=1": JSONSerialization.data(withJSONObject: [row] + extra),
            "/containers/\(id)/json": JSONSerialization.data(withJSONObject: info),
            "/networks": JSONSerialization.data(withJSONObject: [bridge]),
            "/networks/\(network)": JSONSerialization.data(withJSONObject: bridge),
            "/volumes": Data(#"{"Volumes":[{"Name":"data","Driver":"local","Scope":"local"}]}"#.utf8)
        ]
        return ProjectDockerAPI(project: root, writable: writable) { path in
            try #require(responses[path])
        }
    }

    @Test
    func initialStackAndCreateMarkOnlyNewServices() throws {
        let host = compose()
        for operation in ["up","create"] {
            for existing in [false, true] {
                let rows: [Object] = existing ? [["Id": id, "Labels": labels()]] : []
                let (_, data) = try host.checked(model, target: "demo", rows: rows, existing: existing, operation: operation)
                let json = try #require(JSONSerialization.jsonObject(with: data) as? Object)
                let service = try #require((json["services"] as? [String: Object])?["probe"])
                let tags = try #require(service["labels"] as? [String: String])
                #expect(host.cleanup.createdHere(tags) == !existing)
                if existing { #expect(tags[ProjectDockerCleanup.creatorLabel] == "") }
                #expect(!compose(run: "another").cleanup.createdHere(tags))
                let bridge = try #require((json["networks"] as? [String: Object])?["default"])
                #expect(host.cleanup.createdHere(try #require(bridge["labels"] as? [String: String])))
            }
        }
    }

    @Test
    func laterUpPreservesOriginalCreatorMetadata() throws {
        let original = compose(run: "original")
        let later = compose(run: "later")
        var prior = labels()
        prior[ProjectDockerCleanup.creatorLabel] = original.cleanup.creator
        let (_, config) = try later.checked(model, target: "demo", rows: [["Id": id, "Labels": prior]],
                                            existing: true, operation: "up")
        let json = try #require(JSONSerialization.jsonObject(with: config) as? Object)
        let services = try #require(json["services"] as? [String: Object])
        let tags = try #require(services["probe"]?["labels"] as? [String: String])
        #expect(original.cleanup.createdHere(tags))
        #expect(!later.cleanup.createdHere(tags))
    }

    @Test
    func approvedCleanupPreservesVolumesAndDoesNotTrustLegacyLabels() throws {
        var old = labels()
        old["com.chatos.disposable"] = "true"
        old["com.chatos.rollback"] = "true"
        let stopped = try engine(old)
        let withData = try engine(labels(), volume: true, readOnly: false)
        let single = compose()
        #expect(try single.removeArguments([id], api: stopped) == ["rm", id])
        #expect(try single.removeArguments([id], api: withData) == ["rm", id])
        #expect(try single.removeArguments(["-f","demo-probe-1"], api: stopped) == ["rm","--force",id])
        #expect(try single.removeArguments(["-v",id], api: withData) == ["rm","--volumes",id])
        #expect(throws: ProjectCompose.Rejected.self) { try single.removeArguments([id], api: engine(labels(), running: true)) }
        #expect(throws: (any Error).self) { try single.removeArguments([id], api: engine(labels("/other"))) }
        #expect(throws: (any Error).self) { try single.removeArguments([id], api: engine(labels(), writable: false)) }
        #expect(try single.removeArguments([id], api: engine(labels(), autoRemove: true)) == ["rm",id])
        var native = labels()
        native["com.docker.compose.project.config_files"] = root.appendingPathComponent("compose.yaml").path
        native["com.chatos.compose-owner"] = nil
        native["com.chatos.project-root"] = nil
        #expect(try single.removeArguments([id], api: engine(native)) == ["rm",id])
        native["com.chatos.project-root"] = "another-project"
        #expect(throws: ProjectDockerAPI.Failure.self) { try single.removeArguments([id], api: engine(native)) }
    }

    @Test
    func forceRemovalChecksOwnershipInsteadOfCreatorOrStorageType() throws {
        var tags = labels()
        let host = compose()
        tags[ProjectDockerCleanup.creatorLabel] = host.cleanup.creator
        let withData = try engine(tags, volume: true, readOnly: false)
        #expect(try host.removeArguments([id], api: withData) == ["rm",id])
        #expect(try compose(run: "other").removeArguments(["-f",id], api: withData) == ["rm","--force",id])
        #expect(try host.removeArguments(["-fv",String(id.prefix(12))], api: withData) == ["rm","--force","--volumes",id])
        for denied in [try engine(labels("/outside")), try engine(labels(), writable: false)] {
            #expect(throws: (any Error).self) { try host.removeArguments(["--force",id], api: denied) }
        }
        #expect(try compose(run: "other").removeArguments(["demo-probe-1"], api: withData) == ["rm",id])
        let temporary = try engine(tags, running: true)
        #expect(try host.removeArguments(["-f",id], api: temporary) == ["rm","--force",id])
    }

    @Test
    func downChecksEveryMemberAndStoppedNetworkReferencesBeforeWriting() throws {
        let host = compose()
        let valid = try engine(labels(), running: true, volume: true)
        let plan = try host.downPlan(model, project: "demo", api: valid)
        #expect(plan.containers == [id] && plan.running == [id] && plan.networks == [network])
        let external = Data(#"{"services":{"probe":{}},"networks":{"default":{"external":true}}}"#.utf8)
        let preserved = try host.downPlan(external, project: "demo", api: valid)
        #expect(preserved.networks.isEmpty && !preserved.notices.isEmpty)
        let peer: Object = ["Id": String(repeating: "c", count: 64), "State": "exited",
                            "NetworkSettings": ["Networks": ["demo_default":["NetworkID":""]]]]
        let shared = try engine(labels(), extra: [peer])
        #expect(try host.downPlan(model, project: "demo", api: shared).networks.isEmpty)
        #expect(throws: ProjectCompose.Rejected.self) {
            try host.removeNetworkArguments([network], api: shared)
        }
        let foreign = try engine(labels(), extra: [["Id": network, "Labels": labels("/other")]])
        #expect(throws: ProjectCompose.Rejected.self) { try host.downPlan(model, project: "demo", api: foreign) }
        var tags = labels()
        tags["com.docker.compose.service"] = "old"
        let orphan = try engine(tags)
        #expect(try host.downPlan(model, project: "demo", api: orphan).containers.isEmpty)
        #expect(try host.downPlan(model, project: "demo", api: orphan, args: ["down","--remove-orphans"]).containers == [id])
        #expect(try host.downPlan(nil, project: "demo", api: orphan).containers == [id])
        #expect(try host.downPlan(model, project: "demo", api: valid, args: ["rm","probe"]).containers.isEmpty)
        #expect(try host.downPlan(model, project: "demo", api: valid, args: ["rm","-s","probe"]).containers == [id])
        #expect(try host.command(["down","--timeout","3","--rmi","local"]) == ["down","--timeout=3","--rmi=local"])
        #expect(try host.command(["rm","-sf","probe"]) == ["rm","-s","-f","probe"])
        #expect(try host.command(["pull","--policy","missing"]) == ["pull","--policy=missing"])
        for argv in [["down"],["pull"],["rm"]] {
            #expect(throws: ProjectCompose.Rejected.self) { try compose(writable: false).command(argv) }
        }
    }
}

extension ProjectDockerCleanupTests {
    @Test
    func resourceRemovalChecksOwnershipAndAllContainerReferences() throws {
        let host = compose()
        let imageID = "sha256:" + id
        let rootKey = ProjectCompose.rootKey(root.path)
        func fixture(_ key: String, attached: Bool) throws -> ProjectDockerAPI {
            let labels = ["com.chatos.project-root": key]
            let image: Object = ["Id": imageID, "RepoTags": ["demo:latest"], "Labels": labels]
            let volume: Object = ["Name": "data", "Scope": "local", "Driver": "local", "Labels": labels]
            let peer: Object = ["Id": network, "State": "exited", "ImageID": imageID, "Mounts": [["Name":"data"]]]
            let replies: [String: Data] = try [
                "/containers/json?all=1": JSONSerialization.data(withJSONObject: attached ? [peer] : []),
                "/volumes": JSONSerialization.data(withJSONObject: ["Volumes": [volume]]),
                "/images/json?all=1": JSONSerialization.data(withJSONObject: [image])
            ]
            return ProjectDockerAPI(project: root, writable: true) { path in try #require(replies[path]) }
        }
        let own = try fixture(rootKey, attached: false)
        #expect(try host.resourceRemoval(.image, refs: ["demo"], api: own) == ["image","rm","demo:latest"])
        #expect(throws: ProjectCompose.Rejected.self) {
            try host.resourceRemoval(.image, refs: ["demo"], api: own, expectedImages: ["demo":"sha256:" + network])
        }
        #expect(try host.resourceRemoval(.volume, refs: ["data"], api: own) == ["volume","rm","data"])
        for api in [try fixture("foreign", attached: false), try fixture(rootKey, attached: true)] {
            #expect(throws: ProjectCompose.Rejected.self) { try host.resourceRemoval(.volume, refs: ["data"], api: api) }
            #expect(throws: ProjectCompose.Rejected.self) { try host.resourceRemoval(.image, refs: ["demo"], api: api) }
        }
        #expect(throws: ProjectCompose.Rejected.self) {
            try compose(writable: false).resourceRemoval(.volume, refs: ["data"], api: own)
        }
    }

    @Test
    func nativeProofDoesNotFollowRecreatedNames() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var api = try engine(labels())
        api.ownershipDirectory = directory
        var volume: Object = ["Name":"demo_cache","CreatedAt":"first","Scope":"local","Driver":"local",
                              "Labels":["com.docker.compose.project":"demo","com.docker.compose.volume":"cache"]]
        #expect(!api.ownsVolume(volume, rows: []))
        try api.remember(.volume, volume)
        #expect(api.ownsVolume(volume, rows: []))
        volume["CreatedAt"] = "replacement"
        #expect(!api.ownsVolume(volume, rows: []))
        var bridge: Object = ["Name":"demo_front","Scope":"local","Driver":"bridge","Id":network]
        try api.remember(.network, bridge)
        #expect(api.ownsBridge(bridge, rows: []))
        bridge["Id"] = id
        #expect(!api.ownsBridge(bridge, rows: []))
    }

    @Test
    func localAddressPoolsAndPullKeepHostSettingsOut() throws {
        let pool = try ProjectCompose.bridgeIPAM(["config": [["subnet":"10.22.18.0/24", "gateway":"10.22.18.1"]]])
        #expect((pool["config"] as? [Object])?.count == 1)
        #expect(throws: ProjectCompose.Rejected.self) { try ProjectCompose.bridgeIPAM(["driver":"custom"]) }
        let host = compose()
        let api = try engine(labels())
        let pull = Data(#"{"name":"demo","services":{"probe":{"image":"sample","environment":{"SECRET":"private"},"build":{"context":"/"}}}}"#.utf8)
        let (_, projection, _) = try host.resolve(pull, args: ["pull"], api: api)
        let projected = String(decoding: projection, as: UTF8.self)
        #expect(projected.contains("sample") && !projected.contains("private") && !projected.contains("context"))
        #expect(throws: ProjectCompose.Rejected.self) {
            try host.createBridgeArguments(["--driver","host","outside"], api: api)
        }
    }
}

extension ProjectDockerCleanupTests {
    @Test
    func composeDiscoversLocalOptionsAndExcludesHostOverrides() {
        let options = ProjectCompose.localOptions("""
              -t, --timeout int       Timeout
                  --wait              Wait for containers
              -f, --file string       Host path
                  --ssh string        SSH agent
                  --push              Publish images
            """)
        #expect(options["--timeout"]?.takesValue == true)
        #expect(options["-t"]?.name == "--timeout")
        #expect(options["--wait"]?.takesValue == false)
        for key in ["--ssh","--push","--file","-f"] { #expect(options[key] == nil) }
    }
}
