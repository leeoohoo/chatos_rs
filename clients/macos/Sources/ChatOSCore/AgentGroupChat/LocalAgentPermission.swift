/// High-risk capabilities are explicit Agent permissions, not Agent types. The values mirror
/// Relay's staffing permission names so prompts, MCP authorization and the management UI share
/// one vocabulary.
public enum LocalAgentPermission {
    public static let staffHire = "agent.staff.hire"
    public static let staffTerminate = "agent.staff.terminate"
    public static let privateNoteRead = "private.notepad.read"
    public static let privateNoteWrite = "private.notepad.write"
    public static let localTerminal = "private.terminal.execute"
    public static let computerFileRead = "private.computer-files.read"
    public static let localProjectList = "local.project.list"

    /// Profiles created by the first 3.0.3 preview used this role-like capability. Keep it only
    /// as a read-time compatibility marker; the editor normalizes it into explicit permissions.
    public static let legacyProjectSteward = "builtin.project-steward"

    /// Only unversioned legacy profiles mixed grants and Skill identifiers. Never infer
    /// permissions from the Skill list of a current profile, even when grants are empty.
    package static func splitLegacySkills(_ ids: [String]) -> (skills: [String], permissions: [String]) {
        let known: Set<String> = [staffHire, staffTerminate, localProjectList, privateNoteRead,
                                  privateNoteWrite, legacyProjectSteward]
        var permissions = Set(ids.filter(known.contains))
        if permissions.remove(legacyProjectSteward) != nil {
            permissions.formUnion([staffHire, staffTerminate, localProjectList])
        }
        return (ids.filter { !known.contains($0) }, permissions.sorted())
    }

    public static func canManageStaff(_ permissions: [String]) -> Bool {
        let values = Set(permissions)
        return values.contains(legacyProjectSteward)
            || (values.contains(staffHire) && values.contains(staffTerminate))
    }

    public static func canAccessLocalProjects(_ permissions: [String]) -> Bool {
        let values = Set(permissions)
        return values.contains(legacyProjectSteward) || values.contains(localProjectList)
    }

    public static func normalized(
        preserving permissions: [String],
        canManageStaff: Bool,
        canAccessLocalProjects: Bool = false,
        canReadComputerFiles: Bool? = nil,
        canUseLocalTerminal: Bool? = nil,
        canReadNotes: Bool? = nil,
        canWriteNotes: Bool? = nil
    ) -> [String] {
        var values = Set(permissions)
        values.remove(legacyProjectSteward)
        values.remove(staffHire)
        values.remove(staffTerminate)
        values.remove(localProjectList)
        if canManageStaff {
            values.insert(staffHire)
            values.insert(staffTerminate)
        }
        if canAccessLocalProjects { values.insert(localProjectList) }
        if let canReadComputerFiles {
            values.remove(computerFileRead)
            if canReadComputerFiles { values.insert(computerFileRead) }
        }
        if let canUseLocalTerminal {
            values.remove(localTerminal)
            if canUseLocalTerminal { values.insert(localTerminal) }
        }
        if let canReadNotes {
            values.remove(privateNoteRead)
            if canReadNotes { values.insert(privateNoteRead) }
        }
        if let canWriteNotes {
            values.remove(privateNoteWrite)
            if canWriteNotes { values.insert(privateNoteWrite) }
        }
        if !values.contains(privateNoteRead) { values.remove(privateNoteWrite) }
        return values.sorted()
    }
}
