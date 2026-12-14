import Foundation

struct ProjectRunMavenManifest {
    private let project: XMLElement

    init?(data: Data) {
        guard let document = try? XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]),
              document.dtd == nil, let project = document.rootElement(), project.localName == "project" else { return nil }
        self.project = project
    }

    var modules: [String] {
        project.child("modules")?.elements("module").compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) } ?? []
    }

    var lombokVersion: String? {
        let compiler = plugin("maven-compiler-plugin")?.child("configuration")
        if compiler?.value("proc") == "none" || property("maven.compiler.proc") == "none" { return nil }
        let lombok: XMLElement?
        if let processors = compiler?.child("annotationProcessorPaths") {
            lombok = processors.children?.compactMap { $0 as? XMLElement }.first(where: isLombok)
        } else {
            lombok = project.child("dependencies")?.elements("dependency").first(where: isLombok)
        }
        guard let lombok else { return nil }
        let managed = project.child("dependencyManagement")?.child("dependencies")?
            .elements("dependency").first(where: isLombok)
        return resolve(lombok.value("version") ?? managed?.value("version"))
    }

    var minimumJavaMajor: Int? {
        let compiler = plugin("maven-compiler-plugin")?.child("configuration")
        func major(_ declaration: String?) -> Int? {
            guard let value = resolve(declaration) else { return nil }
            return Int(value.hasPrefix("1.") ? value.dropFirst(2) : value[...])
        }
        if let release = major(compiler?.value("release") ?? property("maven.compiler.release")) { return release }
        return ["source", "target"].compactMap { key in
            major(compiler?.value(key) ?? property("maven.compiler.\(key)"))
        }.max() ?? major(property("java.version"))
    }

    var executableBootJar: String? {
        guard project.value("packaging") ?? "jar" == "jar",
              let boot = plugin("spring-boot-maven-plugin"),
              let executions = boot.child("executions")?.elements("execution").filter({ execution in
                  execution.child("goals")?.elements("goal").contains { $0.stringValue == "repackage" } == true
              }), executions.count == 1,
              let execution = executions.first,
              execution.value("phase") == nil || execution.value("phase") == "package",
              let artifactID = project.value("artifactId"),
              let version = resolve(project.value("version") ?? project.child("parent")?.value("version")) else { return nil }
        let build = project.child("build")
        if let directory = build?.value("directory"), directory != "target", directory != "${project.basedir}/target" { return nil }
        let configurations = [boot.child("configuration"), execution.child("configuration")].compactMap { $0 }
        guard configurations.allSatisfy({ config in
            config.child("outputDirectory") == nil && config.child("classifier") == nil && config.child("skip") == nil
        }), property("spring-boot.repackage.skip") == nil else { return nil }
        let name = resolve(build?.value("finalName") ?? "\(artifactID)-\(version)")
        guard let name, !name.isEmpty, !name.contains("/"), !name.contains("\u{0}") else { return nil }
        return "target/\(name).jar"
    }

    private func plugin(_ artifact: String) -> XMLElement? {
        project.child("build")?.child("plugins")?.elements("plugin").first { $0.value("artifactId") == artifact }
    }

    private func isLombok(_ node: XMLElement) -> Bool {
        node.value("groupId") == "org.projectlombok" && node.value("artifactId") == "lombok"
    }

    private func property(_ name: String) -> String? {
        project.child("properties")?.value(name)
    }

    private func resolve(_ value: String?) -> String? {
        guard var value else { return nil }
        for _ in 0..<8 {
            guard let start = value.range(of: "${") else { return value }
            guard let end = value[start.upperBound...].firstIndex(of: "}") else { return nil }
            let key = String(value[start.upperBound..<end])
            let replacement: String?
            switch key {
            case "project.artifactId": replacement = project.value("artifactId")
            case "project.version": replacement = project.value("version") ?? project.child("parent")?.value("version")
            default: replacement = property(key)
            }
            guard let replacement, value.utf8.count + replacement.utf8.count <= 4_096 else { return nil }
            value.replaceSubrange(start.lowerBound...end, with: replacement)
        }
        return nil
    }
}

private extension XMLElement {
    func elements(_ name: String) -> [XMLElement] {
        children?.compactMap { $0 as? XMLElement }.filter { $0.localName == name } ?? []
    }

    func child(_ name: String) -> XMLElement? { elements(name).first }

    func value(_ name: String) -> String? {
        child(name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
