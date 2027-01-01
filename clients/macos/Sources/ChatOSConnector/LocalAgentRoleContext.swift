import Foundation

/// Legacy hiring suggestions sometimes appended a transient vacancy summary.
/// Remove only the hiring fact. Keep follow-on restrictions, the original
/// profile, and all policy/permission checks intact.
enum LocalAgentRoleContext {
    static func current(_ prompt: String) -> String {
        let hiringFacts = [
            #"(?:目前|当前)用户(?:只|仅)要求(?:再)?(?:增加|新增|添加|招聘|创建)[^。！？；\n]{1,100}[，,](?:尚未|还未|未)指定(?:具体)?项目(?:或|和|及)(?:具体)?(?:开发)?任务[；;。]"#,
            #"(?i)the user (?:currently |has )?only (?:asked|requested) (?:for |to )?(?:an? |another |one )?[^.;\n]{1,80}[,;] (?:and )?(?:no (?:specific )?project or task (?:has been )?(?:specified|assigned)|has not (?:specified|assigned) (?:a )?project or task)[.;]"#,
        ]
        var role = prompt
        for fact in hiringFacts {
            role = role.replacingOccurrences(of: "(^|[。！？.\\n])" + fact, with: "$1", options: .regularExpression)
        }
        return role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? prompt : role
    }
}
