import Foundation

extension ProjectCompose {
    /// Plan against the live inventory, never forward a blanket "down" or
    /// "--remove-orphans" to Compose. Service selection and owner checks are
    /// independent of any service names supplied by the sandbox.
    struct DownPlan {
        var running: [String] = []
        var containers: [String] = []
        var networks: [String] = []
        var volumes: [String] = []
        var images: [String] = []
        var imageIDs: [String: String] = [:]
        var notices: [String] = []
        var timeout: String?
        var removeAnonymous = false
        var dryRun = false
    }

    func downPlan(_ data: Data?, project: String, api: ProjectDockerAPI, args: [String] = ["down"]) throws -> DownPlan {
        guard (writable && api.writable) || Self.preview(args), root == api.root, root != "/",
              project.wholeMatch(of: /^[a-z0-9][a-z0-9_-]*$/) != nil else {
            throw Rejected("Compose cleanup needs a writable project and an exact project name.")
        }
        let model = try data.flatMap { try JSONSerialization.jsonObject(with: $0) as? Object }
        let services = model?["services"] as? [String: Object] ?? [:]
        guard data == nil || !services.isEmpty else { throw Rejected("Check the Compose service list.") }
        let onlyOrphans = args.first == "up" || args.first == "create"
        let rm = args.first == "rm"
        let targets = Set(args.dropFirst().filter { !$0.hasPrefix("-") })
        let whole = !onlyOrphans && !rm && targets.isEmpty
        let stop = !rm || args.contains("-s") || args.contains("--stop")
        var plan = DownPlan()
        plan.timeout = args.last { $0.hasPrefix("--timeout=") }
        plan.removeAnonymous = !onlyOrphans && (args.contains("--volumes") || args.contains("-v"))
        plan.dryRun = Self.preview(args)
        let rmi = args.last { $0.hasPrefix("--rmi=") }
        let rows = try api.inventory()
        var matched = Set<String>()
        for row in rows {
            guard let labels = row["Labels"] as? [String: String],
                  labels["com.docker.compose.project"] == project else { continue }
            guard api.belongsToProject(labels), let id = row["Id"] as? String,
                  let service = labels["com.docker.compose.service"] else {
                throw Rejected("Compose stack contains a service outside the selected project.")
            }
            matched.insert(service)
            let orphan = data != nil && services[service] == nil
            if onlyOrphans {
                guard orphan, args.contains("--remove-orphans") else { continue }
            } else {
                if !targets.isEmpty && !targets.contains(service) { continue }
                if orphan && !args.contains("--remove-orphans") && !targets.contains(service) {
                    plan.notices.append("Preserved orphan service " + service)
                    continue
                }
            }
            let container = try api.inspectContainer(id)
            guard container.labels["com.docker.compose.project"] == project,
                  container.labels["com.docker.compose.service"] == service else {
                throw Rejected("Compose membership changed. Recheck the stack.")
            }
            let running = (container.info["State"] as? Object)?["Running"] as? Bool == true
            if (running && !stop) || (labels["com.docker.compose.oneoff"]?.lowercased() == "true" && running) {
                plan.notices.append("Preserved running service " + service)
                continue
            }
            try checkRemoval(container, api: api, stopping: stop, preview: plan.dryRun)
            if running { plan.running.append(id) }
            plan.containers.append(id)
            if let rmi, let id = container.info["Image"] as? String {
                let generated = project + "-" + service
                let ref = (container.info["Config"] as? Object)?["Image"] as? String
                    ?? services[service]?["image"] as? String ?? id
                if rmi == "--rmi=local" && ProjectDockerAPI.canonicalImage(ref) != generated + ":latest" { continue }
                if let previous = plan.imageIDs[ref], previous != id {
                    throw Rejected("Multiple container versions use the same image tag. Verify the image before removal.")
                }
                if plan.imageIDs.updateValue(id, forKey: ref) == nil { plan.images.append(ref) }
            }
        }
        if !onlyOrphans && !targets.isSubset(of: matched.union(services.keys)) {
            throw Rejected("Unknown Compose service. Check docker ps -a.")
        }
        let removing = Set(plan.containers)
        if whole {
            let declared = model?["networks"] as? [String: Object] ?? [:]
            for item in try api.networks() {
                guard let labels = item["Labels"] as? [String: String],
                      labels["com.docker.compose.project"] == project,
                      let key = labels["com.docker.compose.network"] else { continue }
                guard data == nil || declared[key] != nil || args.contains("--remove-orphans") else { continue }
                guard declared[key]?["external"] as? Bool != true, api.ownsBridge(item, rows: rows) else {
                    plan.notices.append("Preserved external or unverified network " + key)
                    continue
                }
                guard let id = item["Id"] as? String, id.wholeMatch(of: /^[a-f0-9]{64}$/) != nil else {
                    throw Rejected("Cannot verify the Compose network ID.")
                }
                let network = try api.object("/networks/" + id)
                guard network["Name"] as? String == item["Name"] as? String else {
                    throw Rejected("Compose network identity changed. Recheck the stack.")
                }
                do {
                    try checkBridgeRemoval(network, id: id, api: api, rows: rows, removing: removing, preview: plan.dryRun)
                    plan.networks.append(id)
                } catch is BridgeInUse { plan.notices.append("Preserved shared network " + key) }
            }
            if plan.removeAnonymous {
                let declared = model?["volumes"] as? [String: Object] ?? [:]
                for item in try api.volumes() {
                    guard let labels = item["Labels"] as? [String: String],
                          labels["com.docker.compose.project"] == project,
                          let key = labels["com.docker.compose.volume"], let name = item["Name"] as? String,
                          data == nil || declared[key] != nil, declared[key]?["external"] as? Bool != true else { continue }
                    if data != nil {
                        let declaredName = declared[key]?["name"] as? String
                        let original = (model?["name"] as? String ?? project) + "_" + key
                        let expected = declaredName == nil || declaredName == original ? project + "_" + key : declaredName
                        guard name == expected else { continue }
                    }
                    _ = try resourceRemoval(.volume, refs: [name], api: api, removing: removing, preview: plan.dryRun)
                    plan.volumes.append(name)
                }
            }
        }
        if !plan.images.isEmpty {
            _ = try resourceRemoval(.image, refs: plan.images, api: api, removing: removing,
                                    preview: plan.dryRun, expectedImages: plan.imageIDs)
        }
        return plan
    }

    func runDown(_ plan: DownPlan, api: ProjectDockerAPI, socket: Int32) throws -> CommandResult {
        var result = CommandResult(status: 0)
        for notice in plan.notices { result.output.append(Data((notice + "\n").utf8)) }
        if !plan.dryRun {
            guard writable && api.writable else { throw Rejected("Compose cleanup requires project_write.") }
            try api.rememberResources(beforeRemoving: plan.containers.map(api.inspectContainer))
        }
        let stop = ["stop"] + (plan.timeout.map { [$0] } ?? [])
        let rm = plan.removeAnonymous ? ["rm","--volumes"] : ["rm"]
        let steps = [(stop, plan.running), (rm, plan.containers), (["network","rm"], plan.networks),
                     (["volume","rm"], plan.volumes), (["image","rm"], plan.images)]
        for (command, ids) in steps {
            for id in ids {
                let args = command + [id]
                let action = args.joined(separator: " ")
                if plan.dryRun {
                    result.output.append(Data("Would run docker \(action)\n".utf8))
                    continue
                }
                let step: CommandResult
                do {
                    if let kind = ProjectDockerAPI.Resource(rawValue: command[0]) {
                        step = try removeResources(kind, refs: [id], api: api, socket: socket, expectedImages: plan.imageIDs)
                    } else {
                        step = try runCLI(args, stdin: Data(), socket: socket)
                    }
                } catch let error as Rejected {
                    step = .failure(error.message)
                } catch {
                    step = .failure("Cannot verify or change this resource. Check the local Docker engine.")
                }
                result.errors.append(step.errors)
                guard step.status == 0 else {
                    result.errors.append(Data("Cleanup incomplete at docker \(action). Recheck the remaining resources.\n".utf8))
                    return CommandResult(status: step.status, output: result.output + step.output, errors: result.errors)
                }
                result.output.append(Data("Completed docker \(action)\n".utf8))
            }
        }
        if result.output.isEmpty { result.output = Data("No matching resources to remove.\n".utf8) }
        return result
    }
}
